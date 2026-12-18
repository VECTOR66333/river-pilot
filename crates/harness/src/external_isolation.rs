//! Control-socket isolation primitives for external-team subprocesses across
//! Linux, macOS, and Windows.
//!
//! Normal owner-initiated tool commands (such as `river-pilot daemon send`)
//! continue to use the daemon's local control socket. This module provides the
//! daemon-side peer check (`check_control_peer`, wired in `daemon/src/run.rs`)
//! and the platform confinement helpers that external-team subprocess launchers
//! apply before allowing external write/shell turns:
//!
//! - **Linux:** `tool_parent` `keeper` subreaper (`PR_SET_DUMPABLE = 0` to block
//!   `ptrace`/`process_vm_writev`/`/proc/<keeper>/mem`) + irrevocable Landlock
//!   ABI v6+ (`LANDLOCK_SCOPE_SIGNAL | LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET`) +
//!   seccomp-BPF filter blocking cross-process `prlimit64` mutations (so no
//!   descendant can terminate `keeper` via `RLIMIT_CPU`), refusing execution
//!   whenever subreaper, Landlock, or seccomp setup fails; session/PID
//!   ancestry, optional `river-pilot-ext-*` cgroup scope, and
//!   `RIVER_PILOT_EXTERNAL_TURN` env checks provide defense in depth.
//! - **macOS:** irrevocable Seatbelt (`sandbox-exec`) profile denying Unix
//!   socket `connect()` to both the raw and canonicalized socket directory
//!   (handling `/tmp` -> `/private/tmp` and `/var/folders` symlinks), plus
//!   session/PID ancestry checks as defense in depth.
//! - **Windows:** Win32 Job Object (without `BREAKAWAY_OK`) held via an owned
//!   duplicated handle and checked with `IsProcessInJob`, failing closed on
//!   handle/query errors while external work is active.
//!
//! Note: `RIVER_PILOT_EXTERNAL_TURN` is checked only as defense in depth (a
//! process can overwrite its own `/proc/<pid>/environ`). External subprocess
//! tools remain disabled in `EXTERNAL_TEAM_ALLOWED_TOOLS` until the follow-up
//! PR wires `LocalExecutor` with full workspace/socket confinement.

use std::sync::{
    Mutex, OnceLock,
    atomic::{AtomicUsize, Ordering},
};

#[cfg(unix)]
use std::collections::BTreeSet;

/// Environment marker set on external-team subprocesses (defense in depth;
/// also signals Linux `keeper` to install irrevocable Landlock confinement).
pub const EXTERNAL_TURN_ENV: &str = "RIVER_PILOT_EXTERNAL_TURN";

/// Prefix for dedicated Linux systemd cgroup scopes created for external-team tools.
pub const EXTERNAL_CGROUP_PREFIX: &str = "river-pilot-ext-";

/// Control-socket and session-bus environment variables stripped from
/// external-team subprocesses.
const STRIPPED_CONTROL_ENVS: &[&str] = &[
    "RIVER_PILOT_CONTROL_SOCKET",
    "RIVER_PILOT_DAEMON_SOCKET",
    "RIVER_PILOT_SOCKET",
    "DBUS_SESSION_BUS_ADDRESS",
];

#[derive(Default)]
struct RegistryState {
    /// Session IDs of external-team tool parents (`(sid, leader_start_time)`).
    #[cfg(unix)]
    sessions: Vec<(i32, Option<u64>)>,
    /// Root/child PIDs directly spawned for external-team commands (`(pid, start_time)`).
    root_pids: Vec<(i32, Option<u64>)>,
    /// Dedicated Linux cgroup scope names started for external-team commands.
    #[cfg(target_os = "linux")]
    scopes: BTreeSet<String>,
    /// Active Win32 Job Object owned duplicated handles on Windows.
    #[cfg(windows)]
    jobs: Vec<usize>,
}

struct Registry {
    state: Mutex<RegistryState>,
    active_count: AtomicUsize,
}

fn registry() -> &'static Registry {
    static REGISTRY: OnceLock<Registry> = OnceLock::new();
    REGISTRY.get_or_init(|| Registry {
        state: Mutex::new(RegistryState::default()),
        active_count: AtomicUsize::new(0),
    })
}

/// Strips control-socket overrides and tags `command` as an external-team process.
pub fn sanitize_external_env(command: &mut tokio::process::Command, mark: &str) {
    for var in STRIPPED_CONTROL_ENVS {
        command.env_remove(var);
    }
    command.env(EXTERNAL_TURN_ENV, mark);
}

/// Queries the running Linux kernel's supported Landlock ABI version, if any.
#[cfg(target_os = "linux")]
pub fn linux_landlock_abi_version() -> Option<i32> {
    const LANDLOCK_CREATE_RULESET_VERSION: u32 = 1;
    // SAFETY: read-only Landlock ABI version query with null attr pointer.
    let version = unsafe {
        nix::libc::syscall(
            nix::libc::SYS_landlock_create_ruleset,
            std::ptr::null::<nix::libc::c_void>(),
            0usize,
            LANDLOCK_CREATE_RULESET_VERSION,
        )
    };
    (version >= 1).then_some(version as i32)
}

/// Returns `Ok(())` when this host can enforce irrevocable kernel isolation
/// for external-team subprocesses, or an actionable refusal reason otherwise.
pub fn external_subprocess_isolation_supported() -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        if cfg!(any(target_arch = "x86_64", target_arch = "aarch64"))
            && linux_landlock_abi_version().is_some_and(|v| v >= 6)
            && !proc_hides_processes()
        {
            return Ok(());
        }
        Err(
            "External team subprocess isolation requires Linux x86_64/aarch64 with Landlock ABI >= 6 (kernel >= 6.12) and /proc visibility without hidepid"
                .to_owned(),
        )
    }
    #[cfg(target_os = "macos")]
    {
        if std::path::Path::new("/usr/bin/sandbox-exec").is_file() {
            Ok(())
        } else {
            Err(
                "External team subprocess isolation requires /usr/bin/sandbox-exec on macOS"
                    .to_owned(),
            )
        }
    }
    #[cfg(windows)]
    {
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
    {
        Err("External team subprocess isolation is unsupported on this platform".to_owned())
    }
}

/// Records that an external-team `tool_parent` leading session `pid` was started.
#[cfg(unix)]
pub fn record_external_session(pid: u32) {
    let pid = pid as i32;
    let started = start_time(pid);
    if let Ok(mut state) = registry().state.lock() {
        prune_dead_roots(&mut state.root_pids);
        prune_reused_sessions(&mut state.sessions);
        upsert_pid(&mut state.sessions, pid, started);
        upsert_pid(&mut state.root_pids, pid, started);
    }
}

/// Keeps `active_count > 0` for an active external-team root PID until dropped.
pub struct ExternalProcessGuard {
    _private: (),
}

impl Drop for ExternalProcessGuard {
    fn drop(&mut self) {
        registry().active_count.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Registers an active external-team root PID for PID-reuse-safe peer checks.
pub fn register_external_process(pid: u32) -> ExternalProcessGuard {
    let pid = pid as i32;
    let started = start_time(pid);
    if let Ok(mut state) = registry().state.lock() {
        prune_dead_roots(&mut state.root_pids);
        upsert_pid(&mut state.root_pids, pid, started);
    }
    registry().active_count.fetch_add(1, Ordering::SeqCst);
    ExternalProcessGuard { _private: () }
}

/// Records a dedicated Linux systemd cgroup scope name for an external-team command.
#[cfg(target_os = "linux")]
pub fn record_external_scope(scope: impl Into<String>) {
    if let Ok(mut state) = registry().state.lock() {
        state.scopes.insert(scope.into());
    }
}

/// Applies irrevocable kernel-enforced confinement on Linux inside an
/// external-team child right before `exec()`:
/// 1. `PR_SET_NO_NEW_PRIVS = 1`
/// 2. Landlock ABI v6+ (`LANDLOCK_SCOPE_SIGNAL | LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET`)
///    blocking all signals to `keeper` and the daemon.
/// 3. Seccomp-BPF filter returning `EPERM` for cross-process `prlimit64`
///    writes (`pid != 0 && new_limit != NULL`), preventing descendants from
///    killing `keeper` by lowering its `RLIMIT_CPU` while preserving self
///    `prlimit64(0, ...)` and read-only queries.
///
/// Only external-team commands (`EXTERNAL_TURN_ENV` set) take this path, so
/// owner commands keep `sudo` and X11/abstract D-Bus intact. Always fails
/// closed (`Err(errno)`) if any layer cannot be installed. Async-signal-safe
/// (zero allocations).
#[cfg(target_os = "linux")]
pub(crate) fn restrict_external_linux_child() -> Result<(), i32> {
    #[repr(C)]
    struct LandlockRulesetAttr {
        handled_access_fs: u64,
        handled_access_net: u64,
        scoped: u64,
    }
    const LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET: u64 = 1 << 0;
    const LANDLOCK_SCOPE_SIGNAL: u64 = 1 << 1;

    // SAFETY: prctl(PR_SET_NO_NEW_PRIVS, 1), Landlock, and seccomp-BPF
    // syscalls use only stack memory and are async-signal-safe between fork
    // and exec.
    unsafe {
        if nix::libc::prctl(nix::libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
            return Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(1));
        }
        let attr = LandlockRulesetAttr {
            handled_access_fs: 0,
            handled_access_net: 0,
            scoped: LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL,
        };
        let fd = nix::libc::syscall(
            nix::libc::SYS_landlock_create_ruleset,
            (&raw const attr).cast::<nix::libc::c_void>(),
            std::mem::size_of::<LandlockRulesetAttr>(),
            0u32,
        ) as nix::libc::c_int;
        if fd < 0 {
            return Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(1));
        }
        let restricted = nix::libc::syscall(nix::libc::SYS_landlock_restrict_self, fd, 0u32) as i32;
        let errno = std::io::Error::last_os_error().raw_os_error().unwrap_or(1);
        let _ = nix::libc::close(fd);
        if restricted != 0 {
            return Err(errno);
        }
        install_prlimit_seccomp_filter()
    }
}

/// Installs an irrevocable seccomp-BPF filter denying cross-process `prlimit64`
/// mutations (`pid != 0 && new_limit != NULL`) with `EPERM`. Requires
/// `PR_SET_NO_NEW_PRIVS = 1` to be set beforehand. Async-signal-safe.
#[cfg(target_os = "linux")]
unsafe fn install_prlimit_seccomp_filter() -> Result<(), i32> {
    #[cfg(any(target_arch = "x86_64", target_arch = "aarch64"))]
    {
        #[repr(C)]
        #[derive(Clone, Copy)]
        struct SockFilter {
            code: u16,
            jt: u8,
            jf: u8,
            k: u32,
        }
        #[repr(C)]
        struct SockFprog {
            len: u16,
            filter: *const SockFilter,
        }
        const BPF_LD_W_ABS: u16 = 0x20;
        const BPF_JMP_JEQ_K: u16 = 0x15;
        const BPF_RET_K: u16 = 0x06;
        const SECCOMP_RET_ALLOW: u32 = 0x7fff_0000;
        const SECCOMP_RET_EPERM: u32 = 0x0005_0000 | (nix::libc::EPERM as u32);
        const fn insn(code: u16, jt: u8, jf: u8, k: u32) -> SockFilter {
            SockFilter { code, jt, jf, k }
        }

        #[cfg(target_arch = "aarch64")]
        const FILTER: [SockFilter; 12] = [
            insn(BPF_LD_W_ABS, 0, 0, 4),              // 0: load arch
            insn(BPF_JMP_JEQ_K, 0, 9, 0xc000_00b7),   // 1: AUDIT_ARCH_AARCH64 else EPERM (11)
            insn(BPF_LD_W_ABS, 0, 0, 0),              // 2: load nr
            insn(BPF_JMP_JEQ_K, 0, 6, 261),           // 3: SYS_prlimit64 else ALLOW (10)
            insn(BPF_LD_W_ABS, 0, 0, 16),             // 4: load args[0] lo32 (pid)
            insn(BPF_JMP_JEQ_K, 4, 0, 0),             // 5: pid == 0 -> ALLOW (10)
            insn(BPF_LD_W_ABS, 0, 0, 32),             // 6: load args[2] lo32 (new_limit)
            insn(BPF_JMP_JEQ_K, 0, 3, 0),             // 7: lo != 0 -> EPERM (11)
            insn(BPF_LD_W_ABS, 0, 0, 36),             // 8: load args[2] hi32 (new_limit)
            insn(BPF_JMP_JEQ_K, 0, 1, 0),             // 9: hi == 0 -> ALLOW (10) else EPERM (11)
            insn(BPF_RET_K, 0, 0, SECCOMP_RET_ALLOW), // 10: ALLOW
            insn(BPF_RET_K, 0, 0, SECCOMP_RET_EPERM), // 11: EPERM
        ];

        #[cfg(target_arch = "x86_64")]
        const FILTER: [SockFilter; 16] = [
            insn(BPF_LD_W_ABS, 0, 0, 4),              // 0: load arch
            insn(BPF_JMP_JEQ_K, 0, 3, 0xc000_003e),   // 1: AUDIT_ARCH_X86_64 else check i386 (5)
            insn(BPF_LD_W_ABS, 0, 0, 0),              // 2: load nr
            insn(BPF_JMP_JEQ_K, 4, 0, 302),           // 3: x86_64 SYS_prlimit64 -> check args (8)
            insn(BPF_JMP_JEQ_K, 3, 9, 0x4000_012e),   // 4: x32 SYS_prlimit64 -> (8) else ALLOW (14)
            insn(BPF_JMP_JEQ_K, 0, 9, 0x4000_0003),   // 5: AUDIT_ARCH_I386 else EPERM (15)
            insn(BPF_LD_W_ABS, 0, 0, 0),              // 6: load nr
            insn(BPF_JMP_JEQ_K, 0, 6, 340), // 7: i386 SYS_prlimit64 -> (8) else ALLOW (14)
            insn(BPF_LD_W_ABS, 0, 0, 16),   // 8: load args[0] lo32 (pid)
            insn(BPF_JMP_JEQ_K, 4, 0, 0),   // 9: pid == 0 -> ALLOW (14)
            insn(BPF_LD_W_ABS, 0, 0, 32),   // 10: load args[2] lo32 (new_limit)
            insn(BPF_JMP_JEQ_K, 0, 3, 0),   // 11: lo != 0 -> EPERM (15)
            insn(BPF_LD_W_ABS, 0, 0, 36),   // 12: load args[2] hi32 (new_limit)
            insn(BPF_JMP_JEQ_K, 0, 1, 0),   // 13: hi == 0 -> ALLOW (14) else EPERM (15)
            insn(BPF_RET_K, 0, 0, SECCOMP_RET_ALLOW), // 14: ALLOW
            insn(BPF_RET_K, 0, 0, SECCOMP_RET_EPERM), // 15: EPERM
        ];

        let prog = SockFprog {
            len: FILTER.len() as u16,
            filter: FILTER.as_ptr(),
        };
        // SAFETY: valid static BPF program passed to PR_SET_SECCOMP under NO_NEW_PRIVS.
        let rc = unsafe {
            nix::libc::prctl(
                nix::libc::PR_SET_SECCOMP,
                nix::libc::SECCOMP_MODE_FILTER,
                &raw const prog,
                0,
                0,
            )
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(1))
        }
    }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        Err(nix::libc::ENOSYS)
    }
}

/// Owns a duplicated Win32 Job Object handle (`JOB_OBJECT_QUERY`) registered
/// for `IsProcessInJob` peer checks on Windows.
#[cfg(windows)]
pub struct ExternalJobGuard {
    handle: usize,
}

#[cfg(windows)]
impl Drop for ExternalJobGuard {
    fn drop(&mut self) {
        if let Ok(mut state) = registry().state.lock()
            && let Some(pos) = state.jobs.iter().position(|h| *h == self.handle)
        {
            state.jobs.swap_remove(pos);
        }
        // SAFETY: `self.handle` is an owned duplicated handle created in `register_external_job`.
        unsafe {
            let _ =
                windows_sys::Win32::Foundation::CloseHandle(self.handle as *mut std::ffi::c_void);
        }
        registry().active_count.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Duplicates and registers an active Win32 Job Object handle (created without
/// `JOB_OBJECT_LIMIT_BREAKAWAY_OK`) so `IsProcessInJob` checks never touch a
/// caller-closed or reused handle.
#[cfg(windows)]
pub fn register_external_job(
    job_handle: std::os::windows::io::BorrowedHandle<'_>,
) -> std::io::Result<ExternalJobGuard> {
    use std::os::windows::io::AsRawHandle as _;
    use windows_sys::Win32::{Foundation::DuplicateHandle, System::Threading::GetCurrentProcess};
    const JOB_OBJECT_QUERY: u32 = 0x0004;
    let mut dup: *mut std::ffi::c_void = std::ptr::null_mut();
    // SAFETY: `job_handle` is a borrowed live Win32 Job Object handle duplicated
    // into this process with query rights.
    let ok = unsafe {
        let me = GetCurrentProcess();
        DuplicateHandle(
            me,
            job_handle.as_raw_handle(),
            me,
            &raw mut dup,
            JOB_OBJECT_QUERY,
            0,
            0,
        )
    };
    if ok == 0 || dup.is_null() {
        return Err(std::io::Error::last_os_error());
    }
    let handle = dup as usize;
    if let Ok(mut state) = registry().state.lock() {
        state.jobs.push(handle);
    }
    registry().active_count.fetch_add(1, Ordering::SeqCst);
    Ok(ExternalJobGuard { handle })
}

/// Builds an irrevocable macOS Seatbelt (`sandbox-exec`) profile denying
/// outbound Unix-socket `connect()` to `socket` and its parent directory
/// using Seatbelt's network-address selectors (`path-literal` and
/// `path-regex`), emitting both raw and canonicalized symlink paths (e.g.
/// `/tmp` and `/private/tmp`, `/var/folders` and `/private/var/folders`).
#[cfg(target_os = "macos")]
pub fn macos_deny_control_socket_profile(socket: &std::path::Path) -> String {
    let escape_str = |s: &str| s.replace('\\', "\\\\").replace('"', "\\\"");
    let escape_regex = |p: &std::path::Path| {
        let mut out = String::new();
        for ch in p.to_string_lossy().chars() {
            if matches!(
                ch,
                '\\' | '.' | '^' | '$' | '*' | '+' | '?' | '(' | ')' | '[' | ']' | '{' | '}' | '|'
            ) {
                out.push('\\');
            }
            out.push(ch);
        }
        escape_str(&out)
    };
    let mut literals = BTreeSet::new();
    let mut dir_regexes = BTreeSet::new();
    literals.insert(escape_str(&socket.to_string_lossy()));
    if let Some(parent) = socket.parent() {
        dir_regexes.insert(escape_regex(parent));
        if let Ok(real_parent) = std::fs::canonicalize(parent) {
            dir_regexes.insert(escape_regex(&real_parent));
            if let Some(name) = socket.file_name() {
                literals.insert(escape_str(&real_parent.join(name).to_string_lossy()));
            }
        }
    }
    if let Ok(real_socket) = std::fs::canonicalize(socket) {
        literals.insert(escape_str(&real_socket.to_string_lossy()));
    }
    let mut profile = String::from("(version 1)\n(allow default)\n");
    for sock in literals {
        profile.push_str(&format!(
            "(deny network-outbound (remote unix-socket (path-literal \"{sock}\")))\n"
        ));
    }
    for dir in dir_regexes {
        profile.push_str(&format!(
            "(deny network-outbound (remote unix-socket (path-regex \"^{dir}(/|$)\")))\n"
        ));
    }
    profile
}

/// Verifies that a local process connecting to the daemon's control socket is
/// NOT an external-team process or any descendant of one.
///
/// Snapshots registry state briefly under the lock and performs all OS process
/// inspection outside the lock so concurrent control connections never
/// serialize on `/proc` or `proc_pidinfo` I/O. Dead sessions with zero
/// surviving members are expired automatically so `fail_closed` never sticks
/// permanently after external turns finish.
pub fn check_control_peer(peer_pid: Option<i32>) -> Result<(), String> {
    let active = registry().active_count.load(Ordering::SeqCst);
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        let (mut root_pids, mut sessions, scopes) = {
            let Ok(state) = registry().state.lock() else {
                return Err(
                    "Control socket access is forbidden for external team processes".to_owned(),
                );
            };
            #[cfg(target_os = "linux")]
            let scopes = state.scopes.clone();
            #[cfg(not(target_os = "linux"))]
            let scopes = BTreeSet::<String>::new();
            (state.root_pids.clone(), state.sessions.clone(), scopes)
        };
        #[cfg(target_os = "linux")]
        let mut scopes = scopes;
        let expired_roots = collect_expired_roots(&mut root_pids);
        let expired_sessions = collect_expired_sessions(&mut sessions);
        #[cfg(target_os = "linux")]
        let expired_scopes = if active == 0 && !scopes.is_empty() {
            collect_expired_scopes(&mut scopes)
        } else {
            Vec::new()
        };
        #[cfg(not(target_os = "linux"))]
        let expired_scopes = Vec::<String>::new();
        if (!expired_roots.is_empty() || !expired_sessions.is_empty() || !expired_scopes.is_empty())
            && let Ok(mut state) = registry().state.lock()
        {
            state
                .root_pids
                .retain(|entry| !expired_roots.contains(entry));
            state
                .sessions
                .retain(|entry| !expired_sessions.contains(entry));
            #[cfg(target_os = "linux")]
            if !expired_scopes.is_empty() && registry().active_count.load(Ordering::SeqCst) == 0 {
                for scope in &expired_scopes {
                    state.scopes.remove(scope);
                }
            }
        }
        let fail_closed =
            active > 0 || !root_pids.is_empty() || !sessions.is_empty() || !scopes.is_empty();
        let Some(pid) = peer_pid.filter(|&pid| pid > 0) else {
            return if fail_closed {
                Err("Control socket access is forbidden for external team processes".to_owned())
            } else {
                Ok(())
            };
        };
        if is_external_pid_unix(pid, active > 0, fail_closed, &root_pids, &sessions, &scopes) {
            return Err(
                "Control socket access is forbidden for external team processes".to_owned(),
            );
        }
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let has_records = registry()
            .state
            .lock()
            .map(|mut s| {
                prune_dead_roots(&mut s.root_pids);
                #[cfg(windows)]
                let has_jobs = !s.jobs.is_empty();
                #[cfg(not(windows))]
                let has_jobs = false;
                !s.root_pids.is_empty() || has_jobs
            })
            .unwrap_or(true);

        let fail_closed = active > 0 || has_records;
        let Some(pid) = peer_pid.filter(|&pid| pid > 0) else {
            return if fail_closed {
                Err("Control socket access is forbidden for external team processes".to_owned())
            } else {
                Ok(())
            };
        };
        if is_external_pid(pid, active > 0, fail_closed) {
            return Err(
                "Control socket access is forbidden for external team processes".to_owned(),
            );
        }
        Ok(())
    }
}

fn upsert_pid(list: &mut Vec<(i32, Option<u64>)>, pid: i32, started: Option<u64>) {
    match list.iter_mut().find(|(existing, _)| *existing == pid) {
        Some(entry) => entry.1 = started,
        None => list.push((pid, started)),
    }
}

fn prune_dead_roots(list: &mut Vec<(i32, Option<u64>)>) {
    list.retain(|&(pid, recorded)| match (recorded, start_time(pid)) {
        (Some(rec), Some(now)) => rec == now,
        (None, Some(_)) => true,
        (_, None) => false,
    });
}

#[cfg(unix)]
fn prune_reused_sessions(list: &mut Vec<(i32, Option<u64>)>) {
    list.retain(|&(pid, recorded)| match (recorded, start_time(pid)) {
        (_, None) => true,
        (Some(rec), Some(now)) => rec == now,
        (None, Some(_)) => true,
    });
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn collect_expired_roots(list: &mut Vec<(i32, Option<u64>)>) -> Vec<(i32, Option<u64>)> {
    let mut expired = Vec::new();
    list.retain(|&(pid, recorded)| {
        let alive = match (recorded, start_time(pid)) {
            (Some(rec), Some(now)) => rec == now,
            (None, Some(_)) => true,
            (_, None) => false,
        };
        if !alive {
            expired.push((pid, recorded));
        }
        alive
    });
    expired
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn collect_expired_sessions(list: &mut Vec<(i32, Option<u64>)>) -> Vec<(i32, Option<u64>)> {
    let mut expired = Vec::new();
    let mut dead_leaders = BTreeSet::new();
    let mut statuses = Vec::with_capacity(list.len());
    for &(pid, recorded) in list.iter() {
        let current = start_time(pid);
        if current.is_none() {
            dead_leaders.insert(pid);
        }
        statuses.push((pid, recorded, current));
    }
    let live_dead_leaders = if dead_leaders.is_empty() {
        BTreeSet::new()
    } else {
        live_sessions_on_host(&dead_leaders)
    };
    list.clear();
    for (pid, recorded, current) in statuses {
        let still_live = match (recorded, current) {
            // Leader exited: retain ONLY while at least one process on the host
            // still belongs to session/group `pid`.
            (_, None) => live_dead_leaders.contains(&pid),
            (Some(rec), Some(now)) => rec == now,
            (None, Some(_)) => true,
        };
        if still_live {
            list.push((pid, recorded));
        } else {
            expired.push((pid, recorded));
        }
    }
    expired
}

/// Returns `true` if Linux `/proc` is mounted with any `hidepid` restriction
/// other than `0`/`off` (such as `hidepid=4`/`ptraceable`, which hides the
/// intentionally `PR_SET_DUMPABLE=0` `keeper` from `/proc` scans), or if
/// `/proc/self/mountinfo` cannot be verified (fail closed).
#[cfg(target_os = "linux")]
pub(crate) fn proc_hides_processes() -> bool {
    let Ok(mountinfo) = std::fs::read_to_string("/proc/self/mountinfo") else {
        return true;
    };
    parse_proc_mountinfo_hides_processes(&mountinfo)
}

#[cfg(target_os = "linux")]
fn parse_proc_mountinfo_hides_processes(mountinfo: &str) -> bool {
    let mut saw_proc = false;
    for line in mountinfo.lines() {
        let Some((left, right)) = line.split_once(" - ") else {
            continue;
        };
        let left_fields: Vec<&str> = left.split_whitespace().collect();
        let right_fields: Vec<&str> = right.split_whitespace().collect();
        if left_fields.get(4).copied() != Some("/proc")
            || right_fields.first().copied() != Some("proc")
        {
            continue;
        }
        saw_proc = true;
        let mount_opts = left_fields.get(5).copied().unwrap_or("");
        let super_opts = right_fields.get(2).copied().unwrap_or("");
        for opt in mount_opts.split(',').chain(super_opts.split(',')) {
            if let Some(val) = opt.strip_prefix("hidepid=")
                && !matches!(val, "0" | "off")
            {
                return true;
            }
        }
    }
    !saw_proc
}

#[cfg(target_os = "linux")]
fn live_sessions_on_host(targets: &BTreeSet<i32>) -> BTreeSet<i32> {
    if proc_hides_processes() {
        // When `/proc` hides non-dumpable or other processes (e.g. `hidepid=4`),
        // a surviving `PR_SET_DUMPABLE=0` keeper is invisible in `/proc`; fail
        // closed and never expire recorded sessions.
        return targets.clone();
    }
    let Ok(entries) = std::fs::read_dir("/proc") else {
        // Fail closed on unexpected /proc read error: treat targets as still live.
        return targets.clone();
    };
    scan_live_sessions(
        targets,
        entries.flatten().filter_map(|entry| {
            entry
                .file_name()
                .to_str()
                .and_then(|s| s.parse::<i32>().ok())
        }),
        |pid| match std::fs::read(format!("/proc/{pid}/stat")) {
            Ok(bytes) => match parse_linux_stat(&bytes) {
                Some((_, pgrp, sid, _)) => ProcScanEntry::Live { pgrp, sid },
                None => ProcScanEntry::Unreadable,
            },
            Err(err)
                if err.kind() == std::io::ErrorKind::NotFound
                    || err.raw_os_error() == Some(nix::libc::ESRCH) =>
            {
                ProcScanEntry::Exited
            }
            Err(_) => ProcScanEntry::Unreadable,
        },
    )
}

#[cfg(target_os = "linux")]
enum ProcScanEntry {
    Live { pgrp: i32, sid: i32 },
    Exited,
    Unreadable,
}

#[cfg(target_os = "linux")]
fn scan_live_sessions(
    targets: &BTreeSet<i32>,
    pids: impl IntoIterator<Item = i32>,
    mut read_pid: impl FnMut(i32) -> ProcScanEntry,
) -> BTreeSet<i32> {
    let mut live = BTreeSet::new();
    for pid in pids {
        match read_pid(pid) {
            ProcScanEntry::Live { pgrp, sid } => {
                if targets.contains(&sid) {
                    live.insert(sid);
                }
                if targets.contains(&pgrp) {
                    live.insert(pgrp);
                }
                if live.len() == targets.len() {
                    break;
                }
            }
            ProcScanEntry::Exited => {}
            ProcScanEntry::Unreadable => {
                // Any denied/unreadable `/proc/<pid>/stat` prevents positive
                // proof that no member survives; fail closed and retain all targets.
                return targets.clone();
            }
        }
    }
    live
}

#[cfg(target_os = "linux")]
enum CgroupScanEntry {
    Live(String),
    Exited,
    Unreadable,
}

#[cfg(target_os = "linux")]
fn scan_live_scopes(
    targets: &BTreeSet<String>,
    pids: impl IntoIterator<Item = i32>,
    mut read_cgroup: impl FnMut(i32) -> CgroupScanEntry,
) -> BTreeSet<String> {
    let mut live = BTreeSet::new();
    for pid in pids {
        match read_cgroup(pid) {
            CgroupScanEntry::Live(content) => {
                for scope in targets {
                    if !live.contains(scope) && content.contains(scope.as_str()) {
                        live.insert(scope.clone());
                    }
                }
                if live.len() == targets.len() {
                    break;
                }
            }
            CgroupScanEntry::Exited => {}
            CgroupScanEntry::Unreadable => {
                // Unreadable cgroup membership cannot prove a scope is empty.
                return targets.clone();
            }
        }
    }
    live
}

#[cfg(target_os = "linux")]
fn live_scopes_on_host(targets: &BTreeSet<String>) -> BTreeSet<String> {
    if proc_hides_processes() {
        return targets.clone();
    }
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return targets.clone();
    };
    scan_live_scopes(
        targets,
        entries.flatten().filter_map(|entry| {
            entry
                .file_name()
                .to_str()
                .and_then(|s| s.parse::<i32>().ok())
        }),
        |pid| match std::fs::read_to_string(format!("/proc/{pid}/cgroup")) {
            Ok(content) => CgroupScanEntry::Live(content),
            Err(err)
                if err.kind() == std::io::ErrorKind::NotFound
                    || err.raw_os_error() == Some(nix::libc::ESRCH) =>
            {
                CgroupScanEntry::Exited
            }
            Err(_) => CgroupScanEntry::Unreadable,
        },
    )
}

#[cfg(target_os = "linux")]
fn collect_expired_scopes(scopes: &mut BTreeSet<String>) -> Vec<String> {
    let live = live_scopes_on_host(scopes);
    let mut expired = Vec::new();
    scopes.retain(|scope| {
        if live.contains(scope) {
            true
        } else {
            expired.push(scope.clone());
            false
        }
    });
    expired
}

#[cfg(target_os = "macos")]
fn live_sessions_on_host(targets: &BTreeSet<i32>) -> BTreeSet<i32> {
    // SAFETY: proc_listallpids(NULL, 0) queries the required buffer size.
    let needed = unsafe { nix::libc::proc_listallpids(std::ptr::null_mut(), 0) };
    if needed <= 0 {
        return targets.clone();
    }
    let mut pids = vec![0i32; (needed as usize).saturating_add(64)];
    let bytes = (pids.len() * std::mem::size_of::<i32>()) as nix::libc::c_int;
    // SAFETY: `pids` is a writable buffer of `bytes` bytes.
    let count = unsafe { nix::libc::proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
    if count < 0 {
        return targets.clone();
    }
    let mut live = BTreeSet::new();
    for &pid in &pids[..(count as usize).min(pids.len())] {
        if pid <= 0 {
            continue;
        }
        // SAFETY: getsid/getpgid are read-only queries.
        let sid = unsafe { nix::libc::getsid(pid) };
        let pgrp = unsafe { nix::libc::getpgid(pid) };
        if sid > 0 && targets.contains(&sid) {
            live.insert(sid);
        }
        if pgrp > 0 && targets.contains(&pgrp) {
            live.insert(pgrp);
        }
        if live.len() == targets.len() {
            break;
        }
    }
    live
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn matches_snapshot_session(
    list: &[(i32, Option<u64>)],
    pid: i32,
    current_start: Option<u64>,
    has_active: bool,
) -> bool {
    let Some(&(_, recorded)) = list.iter().find(|&&(recorded_pid, _)| recorded_pid == pid) else {
        return false;
    };
    match (recorded, current_start) {
        (_, None) => true,
        (Some(rec), Some(now)) => rec == now,
        (None, Some(_)) => has_active,
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn matches_snapshot_root(
    list: &[(i32, Option<u64>)],
    pid: i32,
    current_start: Option<u64>,
    has_active: bool,
) -> bool {
    let Some(&(_, recorded)) = list.iter().find(|&&(recorded_pid, _)| recorded_pid == pid) else {
        return false;
    };
    match (recorded, current_start) {
        (Some(rec), Some(now)) => rec == now,
        (None, Some(_)) => has_active,
        (_, None) => false,
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn matches_recorded_root(
    list: &mut Vec<(i32, Option<u64>)>,
    pid: i32,
    current_start: Option<u64>,
    has_active: bool,
) -> bool {
    let Some(index) = list.iter().position(|(recorded, _)| *recorded == pid) else {
        return false;
    };
    let still_same = match (list[index].1, current_start) {
        (Some(rec), Some(now)) => rec == now,
        (None, Some(_)) => has_active,
        (_, None) => false,
    };
    if !still_same {
        list.swap_remove(index);
    }
    still_same
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AncestryStep {
    /// This process is provably external.
    External,
    /// Process vanished mid-walk; retry from the connecting leaf PID.
    Disappeared,
    /// Continue walking to `ppid` (`<= 1` means root was cleanly reached).
    Parent(i32),
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn walk_ancestry(
    pid: i32,
    max_depth: usize,
    max_retries: usize,
    fail_closed_on_unreadable: bool,
    mut inspect: impl FnMut(i32) -> AncestryStep,
) -> bool {
    for _ in 0..max_retries {
        let mut cur = pid;
        let mut seen = BTreeSet::new();
        let mut parent_disappeared = false;
        let mut reached_root = false;
        for _ in 0..max_depth {
            if cur <= 1 {
                reached_root = true;
                break;
            }
            if !seen.insert(cur) {
                // Unexpected cycle in process ancestry: never treat as clean root.
                return fail_closed_on_unreadable;
            }
            match inspect(cur) {
                AncestryStep::External => return true,
                AncestryStep::Disappeared => {
                    if cur == pid {
                        return fail_closed_on_unreadable;
                    }
                    parent_disappeared = true;
                    break;
                }
                AncestryStep::Parent(ppid) => {
                    if ppid <= 1 {
                        reached_root = true;
                        break;
                    }
                    if ppid == cur {
                        return fail_closed_on_unreadable;
                    }
                    cur = ppid;
                }
            }
        }
        if !parent_disappeared {
            // Exhausting `max_depth` without reaching PID 1 is an incomplete
            // scan (e.g. an external descendant nested >128 levels deep):
            // fail closed rather than allowing the peer!
            return if reached_root {
                false
            } else {
                fail_closed_on_unreadable
            };
        }
    }
    fail_closed_on_unreadable
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn is_external_pid_unix(
    pid: i32,
    has_active: bool,
    fail_closed_on_unreadable: bool,
    root_pids: &[(i32, Option<u64>)],
    sessions: &[(i32, Option<u64>)],
    scopes: &BTreeSet<String>,
) -> bool {
    const MAX_DEPTH: usize = 128;
    const MAX_RETRIES: usize = 3;
    #[cfg(not(target_os = "linux"))]
    let _ = scopes;
    walk_ancestry(
        pid,
        MAX_DEPTH,
        MAX_RETRIES,
        fail_closed_on_unreadable,
        |cur| {
            #[cfg(target_os = "linux")]
            if has_external_environ_linux(cur) || has_external_cgroup_linux(cur, scopes) {
                return AncestryStep::External;
            }
            let Some((ppid, pgrp, sid, started)) = unix_proc_info(cur) else {
                return AncestryStep::Disappeared;
            };
            if matches_snapshot_root(root_pids, cur, Some(started), has_active)
                || (sid > 0 && matches_snapshot_session(sessions, sid, start_time(sid), has_active))
                || (pgrp > 0
                    && (matches_snapshot_session(sessions, pgrp, start_time(pgrp), has_active)
                        || matches_snapshot_root(root_pids, pgrp, start_time(pgrp), has_active)))
            {
                return AncestryStep::External;
            }
            AncestryStep::Parent(ppid)
        },
    )
}

#[cfg(target_os = "linux")]
fn unix_proc_info(pid: i32) -> Option<(i32, i32, i32, u64)> {
    let bytes = std::fs::read(format!("/proc/{pid}/stat")).ok()?;
    parse_linux_stat(&bytes)
}

/// Parses `(ppid, pgrp, sid, starttime)` from raw `/proc/<pid>/stat` bytes,
/// finding the last `)` byte so arbitrary or non-UTF-8 `comm` names (set via
/// `PR_SET_NAME`) can never break parsing.
#[cfg(target_os = "linux")]
fn parse_linux_stat(bytes: &[u8]) -> Option<(i32, i32, i32, u64)> {
    let close = bytes.iter().rposition(|&b| b == b')')?;
    let after = std::str::from_utf8(bytes.get(close + 1..)?).ok()?;
    let mut fields = after.split_whitespace();
    let _state = fields.next()?; // field 3
    let ppid: i32 = fields.next()?.parse().ok()?; // field 4
    let pgrp: i32 = fields.next()?.parse().ok()?; // field 5
    let sid: i32 = fields.next()?.parse().ok()?; // field 6
    let started: u64 = fields.nth(15)?.parse().ok()?; // field 22
    Some((ppid, pgrp, sid, started))
}

#[cfg(target_os = "linux")]
fn has_external_environ_linux(pid: i32) -> bool {
    let Ok(bytes) = std::fs::read(format!("/proc/{pid}/environ")) else {
        return false;
    };
    let prefix = format!("{EXTERNAL_TURN_ENV}=");
    bytes
        .split(|b| *b == 0)
        .any(|entry| entry.starts_with(prefix.as_bytes()))
}

#[cfg(target_os = "linux")]
fn has_external_cgroup_linux(pid: i32, scopes: &BTreeSet<String>) -> bool {
    let Ok(content) = std::fs::read_to_string(format!("/proc/{pid}/cgroup")) else {
        return false;
    };
    content.contains(EXTERNAL_CGROUP_PREFIX)
        || scopes.iter().any(|scope| content.contains(scope.as_str()))
}

#[cfg(target_os = "macos")]
fn unix_proc_info(pid: i32) -> Option<(i32, i32, i32, u64)> {
    let mut info: nix::libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<nix::libc::proc_bsdinfo>() as i32;
    let written = unsafe {
        nix::libc::proc_pidinfo(
            pid,
            nix::libc::PROC_PIDTBSDINFO,
            0,
            (&raw mut info).cast(),
            size,
        )
    };
    (written == size).then(|| {
        // SAFETY: getsid(2) is read-only for the queried pid.
        let sid = unsafe { nix::libc::getsid(pid) };
        (
            info.pbi_ppid as i32,
            info.pbi_pgid as i32,
            sid,
            info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
        )
    })
}

#[cfg(windows)]
fn is_external_pid(pid: i32, has_active: bool, fail_closed_on_unreadable: bool) -> bool {
    use windows_sys::Win32::{
        Foundation::CloseHandle,
        System::{
            JobObjects::IsProcessInJob,
            Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION},
        },
    };

    let Ok(mut state) = registry().state.lock() else {
        return true;
    };
    let current_start = start_time(pid);
    if matches_recorded_root(&mut state.root_pids, pid, current_start, has_active) {
        return true;
    }
    if current_start.is_none() && fail_closed_on_unreadable {
        return true;
    }
    if state.jobs.is_empty() {
        return false;
    }
    // SAFETY: read-only process query handle for `IsProcessInJob`.
    let proc = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid as u32) };
    if proc.is_null() {
        return fail_closed_on_unreadable;
    }
    let mut matched = false;
    for &job in &state.jobs {
        let mut in_job: i32 = 0;
        // SAFETY: `proc` is an open handle and `job` is an owned duplicated Job handle.
        let ok = unsafe { IsProcessInJob(proc, job as *mut std::ffi::c_void, &raw mut in_job) };
        if ok == 0 {
            if fail_closed_on_unreadable {
                matched = true;
                break;
            }
            continue;
        }
        if in_job != 0 {
            matched = true;
            break;
        }
    }
    // SAFETY: `proc` was opened above and is closed exactly once here.
    unsafe {
        let _ = CloseHandle(proc);
    }
    matched
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn is_external_pid(_pid: i32, _has_active: bool, fail_closed_on_unreadable: bool) -> bool {
    fail_closed_on_unreadable
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn start_time(pid: i32) -> Option<u64> {
    unix_proc_info(pid).map(|(_, _, _, started)| started)
}

#[cfg(windows)]
fn start_time(pid: i32) -> Option<u64> {
    use windows_sys::Win32::{
        Foundation::{CloseHandle, FILETIME},
        System::Threading::{GetProcessTimes, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION},
    };
    let proc = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid as u32) };
    if proc.is_null() {
        return None;
    }
    let mut creation = FILETIME {
        dwLowDateTime: 0,
        dwHighDateTime: 0,
    };
    let (mut exit, mut kernel, mut user) = (creation, creation, creation);
    let ok = unsafe {
        GetProcessTimes(
            proc,
            &raw mut creation,
            &raw mut exit,
            &raw mut kernel,
            &raw mut user,
        )
    };
    unsafe {
        let _ = CloseHandle(proc);
    }
    (ok != 0)
        .then(|| (u64::from(creation.dwHighDateTime) << 32) | u64::from(creation.dwLowDateTime))
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn start_time(_pid: i32) -> Option<u64> {
    None
}

#[cfg(all(test, any(target_os = "linux", target_os = "macos")))]
mod tests {
    use super::{AncestryStep, walk_ancestry};

    #[test]
    fn incomplete_ancestry_depth_and_retry_exhaustion_fail_closed() {
        // Chain never reaching PID 1 within max_depth MUST fail closed.
        assert!(
            walk_ancestry(100, 4, 3, true, |pid| AncestryStep::Parent(pid - 1)),
            "exhausting MAX_DEPTH without reaching PID 1 must fail closed"
        );
        // Same chain without retained/active external records allows normal peers.
        assert!(!walk_ancestry(100, 4, 3, false, |pid| {
            AncestryStep::Parent(pid - 1)
        }));
        // Normal chain reaching PID 1 within max_depth is allowed even with retained records.
        assert!(!walk_ancestry(4, 8, 3, true, |pid| {
            AncestryStep::Parent(pid - 1)
        }));
        // Cycle in ancestry fails closed.
        assert!(walk_ancestry(10, 8, 3, true, |pid| {
            AncestryStep::Parent(if pid == 10 { 11 } else { 10 })
        }));
        // Exhausting retries because an intermediate ancestor repeatedly vanishes
        // MUST fail closed whenever retained session records exist (even after
        // `ExternalProcessGuard` drops, i.e., `has_active == false`).
        assert!(
            walk_ancestry(50, 8, 3, true, |pid| {
                if pid == 50 {
                    AncestryStep::Parent(49)
                } else {
                    AncestryStep::Disappeared
                }
            }),
            "exhausting retries on unreadable intermediate ancestor must fail closed"
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_stat_parses_non_utf8_comm_names() {
        // Non-UTF-8 bytes plus `)` inside `comm` (settable via PR_SET_NAME).
        let mut raw = b"4242 (\xff\xfe)evil) S 100 200 300 ".to_vec();
        // Fields 7..21 (15 fields), then field 22 = starttime (987654).
        raw.extend_from_slice(b"0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 987654 0 0\n");
        assert_eq!(super::parse_linux_stat(&raw), Some((100, 200, 300, 987654)));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn proc_mountinfo_detects_hidepid_and_unreadable_entries_preserve_sessions() {
        assert!(!super::parse_proc_mountinfo_hides_processes(
            "31 29 0:26 / /proc rw,nosuid,nodev,noexec,relatime shared:5 - proc proc rw\n"
        ));
        assert!(!super::parse_proc_mountinfo_hides_processes(
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=0\n"
        ));
        assert!(!super::parse_proc_mountinfo_hides_processes(
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=off\n"
        ));
        for restricted in [
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=4\n",
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=ptraceable\n",
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=2\n",
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=invisible\n",
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=1\n",
            "31 29 0:26 / /proc rw,relatime - proc proc rw,hidepid=noaccess\n",
            // Missing /proc entry fails closed.
            "31 29 0:26 / /sys rw,relatime - sysfs sysfs rw\n",
        ] {
            assert!(
                super::parse_proc_mountinfo_hides_processes(restricted),
                "must fail closed for mountinfo: {restricted:?}"
            );
        }

        // Dropped guard + surviving hidden/unreadable keeper in session 4242:
        // encountering an unreadable `/proc/<pid>/stat` MUST retain session 4242
        // (keeping `fail_closed = true`) so detached descendants are still rejected!
        let mut targets = std::collections::BTreeSet::new();
        targets.insert(4242);
        let retained = super::scan_live_sessions(&targets, [100, 200], |pid| {
            if pid == 100 {
                super::ProcScanEntry::Live { pgrp: 1, sid: 1 }
            } else {
                super::ProcScanEntry::Unreadable
            }
        });
        assert!(
            retained.contains(&4242),
            "unreadable /proc entry must preserve external session and fail_closed state"
        );
        // Conversely, when all readable entries belong to other sessions and
        // gone PIDs return Exited, the dead session cleanly expires.
        let expired = super::scan_live_sessions(&targets, [100, 200], |pid| {
            if pid == 100 {
                super::ProcScanEntry::Live { pgrp: 1, sid: 1 }
            } else {
                super::ProcScanEntry::Exited
            }
        });
        assert!(expired.is_empty());
    }

    // Serialize global REGISTRY mutations and reap helper children even on panic.
    static REGISTRY_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    struct KillChildOnDrop(std::process::Child);

    impl Drop for KillChildOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    #[test]
    fn dead_external_session_expires_and_does_not_lock_out_owner() {
        let _guard = REGISTRY_TEST_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let mut child = KillChildOnDrop(
            std::process::Command::new("sleep")
                .arg("30")
                .spawn()
                .expect("spawn sleep"),
        );
        let pid = child.0.id();
        super::record_external_session(pid);
        assert!(
            super::check_control_peer(None).is_err(),
            "active session must fail closed for unknown peer"
        );
        let _ = child.0.kill();
        let _ = child.0.wait();
        assert!(
            super::check_control_peer(None).is_ok(),
            "expired session with zero live members must not leave fail_closed stuck forever"
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn dead_external_scope_expires_while_live_and_unreadable_scopes_stay_fail_closed() {
        let _guard = REGISTRY_TEST_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let mut targets = std::collections::BTreeSet::new();
        targets.insert("river-pilot-tool-live-1.scope".to_owned());
        targets.insert("river-pilot-tool-dead-2.scope".to_owned());

        let retained = super::scan_live_scopes(&targets, [10, 20], |pid| match pid {
            10 => super::CgroupScanEntry::Live(
                "0::/user.slice/river-pilot-tool-live-1.scope\n".to_owned(),
            ),
            _ => super::CgroupScanEntry::Exited,
        });
        assert!(retained.contains("river-pilot-tool-live-1.scope"));
        assert!(!retained.contains("river-pilot-tool-dead-2.scope"));

        let unreadable = super::scan_live_scopes(&targets, [10, 20], |pid| match pid {
            10 => super::CgroupScanEntry::Live("0::/user.slice/other.scope\n".to_owned()),
            _ => super::CgroupScanEntry::Unreadable,
        });
        assert_eq!(unreadable, targets);

        super::record_external_scope("river-pilot-tool-nonexistent-dead-scope-999.scope");
        assert!(
            super::check_control_peer(None).is_ok(),
            "dead recorded scope must expire instead of permanently wedging fail_closed"
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn seeded_fuzz_parse_linux_stat_and_walk_ancestry_never_panic() {
        let mut seed = 0xdead_beef_cafe_babeu64;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };

        for _ in 0..250 {
            let len = (next() as usize) % 160;
            let mut raw = Vec::with_capacity(len);
            for _ in 0..len {
                let b = match next() % 12 {
                    0 => b')',
                    1 => b'(',
                    2 => b' ',
                    3 => b'0' + (next() % 10) as u8,
                    4 => b'-',
                    5 => 0xff,
                    _ => (next() & 0xff) as u8,
                };
                raw.push(b);
            }
            let _ = super::parse_linux_stat(&raw);
        }

        for _ in 0..200 {
            let n = ((next() as usize) % 24) + 2;
            let mut parents = Vec::with_capacity(n);
            for _ in 0..n {
                let roll = next() % 10;
                if roll == 0 {
                    parents.push(None);
                } else if roll == 1 {
                    parents.push(Some(1));
                } else {
                    parents.push(Some(((next() as usize) % n) as i32 + 2));
                }
            }
            let start = ((next() as usize) % n) as i32 + 2;
            let ext_pid = ((next() as usize) % n) as i32 + 2;
            let fail_closed = (next() & 1) == 1;
            let has_external = (next() & 2) != 0;
            let _ = walk_ancestry(start, 16, 3, fail_closed, |pid| {
                if has_external && pid == ext_pid {
                    return AncestryStep::External;
                }
                match parents.get((pid - 2) as usize).copied().flatten() {
                    Some(ppid) => AncestryStep::Parent(ppid),
                    None => AncestryStep::Disappeared,
                }
            });
        }
    }
}
