#![allow(
    clippy::disallowed_methods,
    reason = "integration test spawns isolated child processes to prove control-socket isolation"
)]
//! Proof tests for daemon control-socket isolation against external-team
//! processes and their descendants (Linux `tool_parent` `keeper` + Landlock
//! `LANDLOCK_SCOPE_SIGNAL`, macOS Seatbelt with symlink-resolved socket paths,
//! and Windows owned duplicated Job Object handles).

#[cfg(unix)]
mod common;

#[cfg(unix)]
use std::time::Duration;

use anyhow::Result;
use river_pilot_harness::external_isolation;

#[cfg(unix)]
#[test]
fn external_team_processes_and_escaped_descendants_cannot_reach_control_socket() -> Result<()> {
    use anyhow::Context;
    use river_pilot_daemon::{Dirs, control};

    let home = tempfile::tempdir()?;
    let runtime = home.path().join("run");
    fs_err::create_dir_all(&runtime)?;
    // SAFETY: single-threaded before starting the Tokio runtime; sealed under `home`.
    unsafe {
        common::seal(home.path());
        std::env::set_var("HOME", home.path());
        std::env::set_var("XDG_CONFIG_HOME", home.path().join("config"));
        std::env::set_var("XDG_DATA_HOME", home.path().join("data"));
        std::env::set_var("XDG_STATE_HOME", home.path().join("state"));
        std::env::set_var("XDG_RUNTIME_DIR", &runtime);
    }
    let dirs = Dirs::from_env()?;
    common::assert_isolated(&dirs, home.path());
    fs_err::create_dir_all(&dirs.root)?;

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let server = tokio::spawn({
            let dirs = dirs.clone();
            async move { common::run(&dirs).await }
        });

        let deadline = std::time::Instant::now() + Duration::from_secs(15);
        while control::status(&dirs)["running"] != true {
            anyhow::ensure!(
                std::time::Instant::now() < deadline,
                "daemon control socket did not become ready"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        // 1. Normal owner client succeeds on `control.sock` with real daemon metadata.
        let owner_before = control::status(&dirs);
        assert_eq!(owner_before["running"], true, "{owner_before}");
        assert!(owner_before.get("error").is_none(), "{owner_before}");
        assert!(
            owner_before["host"].is_string() && owner_before["pid"].is_number(),
            "owner status must carry daemon metadata: {owner_before}"
        );

        // 2. Direct registered external-team child (without relying on env alone,
        //    so this exercises BOTH Linux and macOS peer-PID checks) attempting
        //    to connect to `control.sock` — even when delayed 150ms between
        //    `connect()` and `write()` — receives the exact JSON refusal frame!
        let self_bin = fs_err::canonicalize(std::env::current_exe()?)?;
        let gate_file = home.path().join("direct_go");
        let direct_sock_out = {
            let mut cmd = tokio::process::Command::new(&self_bin);
            cmd.args([
                "--exact",
                "direct_socket_probe_helper",
                "--ignored",
                "--nocapture",
            ])
            .env("RP_TEST_SOCK", &dirs.socket)
            .env("RP_TEST_GATE", &gate_file)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
            // Deliberately do NOT rely on `EXTERNAL_TURN_ENV` here: strip it
            // with `env_remove` so rejection MUST come from PID registration
            // (works identically on Linux AND macOS!).
            cmd.env_remove(external_isolation::EXTERNAL_TURN_ENV);
            let child = cmd.spawn().context("spawning direct external child")?;
            let pid = child.id().context("direct child pid")?;
            let _guard = external_isolation::register_external_process(pid);
            fs_err::write(&gate_file, "go")?;
            child.wait_with_output().await?
        };
        let raw_reply = String::from_utf8_lossy(&direct_sock_out.stdout);
        assert!(
            raw_reply.contains("Control socket access is forbidden"),
            "registered external child (even without env marker) must receive refusal, got: {raw_reply}"
        );

        // 2b. `river-pilot-daemon status` launched as a registered external child
        //     must report the control-socket error rather than `running: true`.
        let daemon_bin = fs_err::canonicalize(env!("CARGO_BIN_EXE_river-pilot-daemon"))?;
        let cli_gate = home.path().join("cli_go");
        let mut cli_cmd = tokio::process::Command::new("sh");
        cli_cmd
            .args([
                "-c",
                "while [ ! -f \"$2\" ]; do sleep 0.01; done; exec \"$1\" status",
                "sh",
                daemon_bin.to_str().unwrap(),
                cli_gate.to_str().unwrap(),
            ])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
        external_isolation::sanitize_external_env(&mut cli_cmd, "ext-cli-test");
        let cli_child = cli_cmd.spawn().context("spawning external daemon CLI")?;
        let cli_pid = cli_child.id().context("cli child pid")?;
        let _cli_guard = external_isolation::register_external_process(cli_pid);
        fs_err::write(&cli_gate, "go")?;
        let cli_out = cli_child.wait_with_output().await?;
        drop(_cli_guard);
        let cli_stdout = String::from_utf8_lossy(&cli_out.stdout);
        let parsed: serde_json::Value = serde_json::from_str(cli_stdout.trim())
            .with_context(|| format!("expected JSON output from daemon status, got: {cli_stdout}"))?;
        assert!(
            parsed["error"]
                .as_str()
                .is_some_and(|e| e.contains("Control socket access is forbidden")),
            "external CLI must receive explicit forbidden error, got: {parsed}"
        );
        assert!(
            parsed.get("host").is_none() && parsed.get("pid").is_none(),
            "external CLI must receive no daemon status metadata, got: {parsed}"
        );

        // 3. Linux proof against double-fork + `setsid` + `env -i` + attempting
        //    BOTH `SIGKILL` AND `prlimit64(RLIMIT_CPU, (0, 0))` against its
        //    reparented `keeper` subreaper:
        //    launch under `river-pilot-daemon --river-pilot-tool-parent` (which
        //    spawns `keeper` with `PR_SET_CHILD_SUBREAPER` + `PR_SET_DUMPABLE=0`
        //    and applies Landlock ABI v6+ `LANDLOCK_SCOPE_SIGNAL` + seccomp-BPF
        //    cross-process `prlimit64` denial to the external child), record its
        //    session, spawn a detached `setsid` `env -i` grandchild that tries
        //    `kill -9 $PPID` AND `prlimit64($PPID, RLIMIT_CPU, (0, 0))` (both MUST
        //    fail with EPERM!), and then connects directly to `control.sock`!
        #[cfg(target_os = "linux")]
        {
            if external_isolation::external_subprocess_isolation_supported().is_ok() {
                let result_file = home.path().join("escaped_result.txt");
                let script = r#"(setsid env -i RP_TEST_SOCK="$1" RP_TEST_OUT="$2" "$3" --exact linux_escaped_probe_helper --ignored --nocapture) </dev/null >/dev/null 2>&1 &
exit 0"#;
                river_pilot_harness::tool_parent::set_program(daemon_bin.clone());
                let mut escaped_cmd = tokio::process::Command::new(&daemon_bin);
                river_pilot_harness::tool_parent::wrap(
                    &mut escaped_cmd,
                    &[
                        "sh".as_ref(),
                        "-c".as_ref(),
                        script.as_ref(),
                        "sh".as_ref(),
                        dirs.socket.as_os_str(),
                        result_file.as_os_str(),
                        self_bin.as_os_str(),
                    ],
                );
                external_isolation::sanitize_external_env(&mut escaped_cmd, "ext-escaped-test");
                escaped_cmd.stdin(std::process::Stdio::null());
                let mut child = escaped_cmd.spawn().context("spawning tool_parent")?;
                let pid = child.id().context("child pid")?;
                external_isolation::record_external_session(pid);
                let _guard = external_isolation::register_external_process(pid);

                let status = child.wait().await?;
                assert!(status.success(), "wrapper exited {status}");

                let wait_deadline = std::time::Instant::now() + Duration::from_secs(10);
                let reply = loop {
                    if let Ok(text) = fs_err::read_to_string(&result_file)
                        && !text.is_empty()
                    {
                        break text;
                    }
                    anyhow::ensure!(
                        std::time::Instant::now() < wait_deadline,
                        "escaped grandchild never wrote control-socket response"
                    );
                    tokio::time::sleep(Duration::from_millis(50)).await;
                };
                assert!(
                    reply.contains("sigkill=true"),
                    "SIGKILL to keeper MUST be blocked by Landlock, got: {reply}"
                );
                assert!(
                    reply.contains("prlimit=true"),
                    "cross-process prlimit64(RLIMIT_CPU) to keeper MUST be blocked by seccomp-BPF, got: {reply}"
                );
                assert!(
                    reply.contains("Control socket access is forbidden"),
                    "double-forked setsid env -i grandchild MUST be refused on control.sock, got: {reply}"
                );
            }
        }

        // 3b. macOS proof: irrevocable Seatbelt profile denies outbound AF_UNIX
        //     connect() even through a symlinked socket directory (like `/tmp` ->
        //     `/private/tmp`) and across double-fork + `env -i`.
        #[cfg(target_os = "macos")]
        {
            let profile = external_isolation::macos_deny_control_socket_profile(&dirs.socket);
            let result_file = home.path().join("macos_seatbelt_result.txt");
            let script = r#"(env -i RP_TEST_SOCK="$1" RP_TEST_OUT="$2" "$3" --exact macos_seatbelt_probe_helper --ignored --nocapture) </dev/null >/dev/null 2>&1 &
exit 0"#;
            let mut sb = tokio::process::Command::new("/usr/bin/sandbox-exec");
            sb.args([
                "-p",
                &profile,
                "sh",
                "-c",
                script,
                "sh",
                dirs.socket.to_str().unwrap(),
                result_file.to_str().unwrap(),
                self_bin.to_str().unwrap(),
            ])
            .stdin(std::process::Stdio::null());
            let mut child = sb.spawn().context("spawning sandbox-exec")?;
            let pid = child.id().context("sandbox-exec pid")?;
            external_isolation::record_external_session(pid);
            let _guard = external_isolation::register_external_process(pid);
            let status = child.wait().await?;
            assert!(status.success(), "sandbox-exec exited {status}");
            let wait_deadline = std::time::Instant::now() + Duration::from_secs(10);
            let reply = loop {
                if let Ok(text) = fs_err::read_to_string(&result_file)
                    && !text.is_empty()
                {
                    break text;
                }
                anyhow::ensure!(
                    std::time::Instant::now() < wait_deadline,
                    "macOS Seatbelt child never wrote result"
                );
                tokio::time::sleep(Duration::from_millis(50)).await;
            };
            assert!(
                reply.starts_with("BLOCKED:"),
                "macOS Seatbelt profile MUST block AF_UNIX connect to control.sock, got: {reply}"
            );
        }

        // 4. `check_control_peer(None)` fails closed while an active external
        //    guard exists, and recovers to `Ok(())` once every external guard
        //    and session member has exited (no permanent owner lockout).
        {
            let mut dummy = std::process::Command::new("sleep").arg("30").spawn()?;
            let _active = external_isolation::register_external_process(dummy.id());
            assert!(external_isolation::check_control_peer(None).is_err());
            let _ = dummy.kill();
            let _ = dummy.wait();
        }
        let expire_deadline = std::time::Instant::now() + Duration::from_secs(5);
        while external_isolation::check_control_peer(None).is_err() {
            anyhow::ensure!(
                std::time::Instant::now() < expire_deadline,
                "dead external sessions should expire once keeper and descendants exit"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        // 5. Normal owner client STILL succeeds cleanly with full status metadata
        //    and no error after rejecting external callers.
        let owner_after = control::status(&dirs);
        assert_eq!(owner_after["running"], true, "{owner_after}");
        assert!(owner_after.get("error").is_none(), "{owner_after}");
        assert!(
            owner_after["host"].is_string() && owner_after["pid"].is_number(),
            "owner status must remain healthy after external refusals: {owner_after}"
        );

        let _ = control::stop(&dirs);
        let _ = tokio::time::timeout(Duration::from_secs(10), server).await;
        Ok(())
    })
}

/// Re-executed helper process for step 2: waits for `RP_TEST_GATE`, connects
/// to `RP_TEST_SOCK`, waits 150ms before sending `status\n`, and prints the reply.
#[cfg(unix)]
#[test]
#[ignore = "helper re-executed by external_team_processes_and_escaped_descendants_cannot_reach_control_socket"]
fn direct_socket_probe_helper() -> Result<()> {
    use std::io::{Read as _, Write as _};
    use std::os::unix::net::UnixStream;

    let sock = std::env::var_os("RP_TEST_SOCK").expect("RP_TEST_SOCK");
    let gate = std::path::PathBuf::from(std::env::var_os("RP_TEST_GATE").expect("RP_TEST_GATE"));
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !gate.exists() {
        anyhow::ensure!(
            std::time::Instant::now() < deadline,
            "timed out waiting for gate file"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    let mut stream = UnixStream::connect(&sock)?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    std::thread::sleep(Duration::from_millis(150));
    stream.write_all(b"status\n")?;
    let mut buf = String::new();
    let _ = stream.read_to_string(&mut buf);
    print!("{buf}");
    Ok(())
}

/// Re-executed helper process for step 3 (Linux): runs detached after
/// `setsid env -i`, attempts `SIGKILL` and `prlimit64(RLIMIT_CPU, (0, 0))`
/// against its reparented `keeper` parent, connects to `RP_TEST_SOCK`, and
/// writes the result to `RP_TEST_OUT`.
#[cfg(target_os = "linux")]
#[test]
#[ignore = "helper re-executed by external_team_processes_and_escaped_descendants_cannot_reach_control_socket"]
fn linux_escaped_probe_helper() -> Result<()> {
    use std::io::{Read as _, Write as _};
    use std::os::unix::net::UnixStream;

    #[repr(C)]
    struct Rlimit64 {
        rlim_cur: u64,
        rlim_max: u64,
    }
    unsafe extern "C" {
        fn prlimit64(
            pid: i32,
            resource: i32,
            new_limit: *const Rlimit64,
            old_limit: *mut Rlimit64,
        ) -> i32;
    }

    let sock = std::env::var_os("RP_TEST_SOCK").expect("RP_TEST_SOCK");
    let out_path = std::env::var_os("RP_TEST_OUT").expect("RP_TEST_OUT");
    std::thread::sleep(Duration::from_millis(300));
    let ppid = rustix::process::getppid().expect("expected reparented keeper parent");
    let sigkill_blocked = matches!(
        rustix::process::kill_process(ppid, rustix::process::Signal::KILL),
        Err(rustix::io::Errno::PERM)
    );
    let zero = Rlimit64 {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // RLIMIT_CPU is 0 on all Linux architectures.
    // SAFETY: valid pointer to initialized `Rlimit64` struct and null `old_limit`.
    let rc = unsafe {
        prlimit64(
            ppid.as_raw_nonzero().get(),
            0,
            &raw const zero,
            std::ptr::null_mut(),
        )
    };
    let prlimit_blocked =
        rc == -1 && std::io::Error::last_os_error().raw_os_error() == Some(1 /* EPERM */);
    std::thread::sleep(Duration::from_millis(100));
    let mut stream = UnixStream::connect(&sock)?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    stream.write_all(b"status\n")?;
    let mut reply = String::new();
    let _ = stream.read_to_string(&mut reply);
    fs_err::write(
        &out_path,
        format!("sigkill={sigkill_blocked} prlimit={prlimit_blocked} reply={reply}"),
    )?;
    Ok(())
}

/// Re-executed helper process for step 3b (macOS): runs inside Seatbelt after
/// `env -i`, attempts to connect to `RP_TEST_SOCK`, and writes `BLOCKED:<errno>`
/// or `CONNECTED` to `RP_TEST_OUT`.
#[cfg(target_os = "macos")]
#[test]
#[ignore = "helper re-executed by external_team_processes_and_escaped_descendants_cannot_reach_control_socket"]
fn macos_seatbelt_probe_helper() -> Result<()> {
    use std::os::unix::net::UnixStream;

    let sock = std::env::var_os("RP_TEST_SOCK").expect("RP_TEST_SOCK");
    let out_path = std::env::var_os("RP_TEST_OUT").expect("RP_TEST_OUT");
    let result = match UnixStream::connect(&sock) {
        Ok(_) => "CONNECTED".to_owned(),
        Err(err) => format!("BLOCKED:{}", err.raw_os_error().unwrap_or(-1)),
    };
    fs_err::write(&out_path, result)?;
    Ok(())
}

#[cfg(windows)]
#[test]
fn windows_external_job_object_is_rejected_by_control_peer_check() -> Result<()> {
    use windows_sys::Win32::{
        Foundation::CloseHandle,
        System::{
            JobObjects::{
                AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
                SetInformationJobObject,
            },
            Threading::{OpenProcess, PROCESS_ALL_ACCESS},
        },
    };
    let job = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
    anyhow::ensure!(!job.is_null(), "CreateJobObjectW failed");
    let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    let ok = unsafe {
        SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            (&raw const info).cast(),
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
    };
    anyhow::ensure!(ok != 0, "SetInformationJobObject failed");

    let mut child = std::process::Command::new("cmd")
        .args(["/C", "ping -n 10 127.0.0.1 >nul"])
        .spawn()?;
    let proc = unsafe { OpenProcess(PROCESS_ALL_ACCESS, 0, child.id()) };
    anyhow::ensure!(!proc.is_null(), "OpenProcess failed");
    let assigned = unsafe { AssignProcessToJobObject(job, proc) };
    unsafe {
        let _ = CloseHandle(proc);
    }
    anyhow::ensure!(assigned != 0, "AssignProcessToJobObject failed");

    let guard = external_isolation::register_external_job(unsafe {
        std::os::windows::io::BorrowedHandle::borrow_raw(job)
    })?;
    // Closing the caller's original handle MUST NOT invalidate the guard's
    // owned duplicated handle (nor kill the process while the guard holds it).
    unsafe {
        let _ = CloseHandle(job);
    }
    assert!(
        external_isolation::check_control_peer(Some(child.id() as i32)).is_err(),
        "process inside external Job Object must be refused even after caller closes original handle"
    );
    assert!(
        external_isolation::check_control_peer(None).is_err(),
        "unknown peer PID must fail closed while external job is active"
    );
    assert!(external_isolation::check_control_peer(Some(std::process::id() as i32)).is_ok());

    drop(guard);
    let _ = child.kill();
    let _ = child.wait();
    Ok(())
}
