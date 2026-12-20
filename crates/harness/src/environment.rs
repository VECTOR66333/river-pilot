use std::collections::BTreeSet;
use std::ffi::{OsStr, OsString};
#[cfg(unix)]
use std::os::unix::ffi::OsStringExt;
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, OnceLock};
#[cfg(unix)]
use std::time::Duration;

#[cfg(unix)]
use anyhow::Context;
use anyhow::{Result, bail};
use parking_lot::Mutex;
use tokio::process::Command;
#[cfg(unix)]
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    sync::OnceCell,
    time::timeout,
};
#[cfg(unix)]
use tracing::debug;

#[cfg(unix)]
static LOGIN_SHELL: AtomicBool = AtomicBool::new(false);
#[cfg(unix)]
static SUBPROCESS_PATH: OnceCell<OsString> = OnceCell::const_new();
#[cfg(unix)]
const PATH_MARKER: &[u8] = b"\0RIVER_PILOT_PATH\0";

#[derive(Clone, Debug)]
struct PinnedBinary {
    found: PathBuf,
}

static PINNED_GIT: OnceLock<PinnedBinary> = OnceLock::new();
static PINNED_GH: OnceLock<PinnedBinary> = OnceLock::new();
static PINNED_SSH: OnceLock<PinnedBinary> = OnceLock::new();
static SHARED_WORKSPACES: LazyLock<Mutex<BTreeSet<PathBuf>>> =
    LazyLock::new(|| Mutex::new(BTreeSet::new()));
static SHARED_WORKSPACE_RAW: LazyLock<Mutex<BTreeSet<PathBuf>>> =
    LazyLock::new(|| Mutex::new(BTreeSet::new()));
static SHARED_WORKSPACES_FAIL_CLOSED: AtomicBool = AtomicBool::new(false);
#[cfg(all(test, target_os = "linux"))]
static FORCE_NO_LANDLOCK: AtomicBool = AtomicBool::new(false);
#[cfg(all(test, target_os = "macos"))]
static FORCE_NO_SANDBOX_EXEC: AtomicBool = AtomicBool::new(false);

/// Returns `Ok(())` when this host can enforce kernel-level `no-exec`
/// confinement on registered shared workspaces (Linux Landlock ABI >= 2 with
/// `LANDLOCK_ACCESS_FS_REFER` so cross-directory `git mv` / `git push` still
/// work outside shared workspaces, or macOS `/usr/bin/sandbox-exec`), or a
/// plain status reason otherwise (Windows, Linux with Landlock ABI < 2, or
/// macOS without `/usr/bin/sandbox-exec` — W2 fails closed for shared
/// repositories while keeping automatic git working for unshared repositories).
pub fn kernel_no_exec_supported() -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        #[cfg(test)]
        if FORCE_NO_LANDLOCK.load(Ordering::Acquire) {
            return Err(
                "Automatic git/gh/ssh is disabled for shared repositories: Linux kernel no-exec sandbox (Landlock ABI >= 2) is unavailable"
                    .to_owned(),
            );
        }
        if crate::external_isolation::linux_landlock_abi_version().is_some_and(|v| v >= 2) {
            Ok(())
        } else {
            Err(
                "Automatic git/gh/ssh is disabled for shared repositories: Linux kernel no-exec sandbox (Landlock ABI >= 2) is unavailable"
                    .to_owned(),
            )
        }
    }
    #[cfg(target_os = "macos")]
    {
        #[cfg(test)]
        if FORCE_NO_SANDBOX_EXEC.load(Ordering::Acquire) {
            return Err(
                "Automatic git/gh/ssh is disabled for shared repositories: macOS kernel no-exec sandbox (/usr/bin/sandbox-exec) is unavailable"
                    .to_owned(),
            );
        }
        if Path::new("/usr/bin/sandbox-exec").is_file() {
            Ok(())
        } else {
            Err(
                "Automatic git/gh/ssh is disabled for shared repositories: macOS kernel no-exec sandbox (/usr/bin/sandbox-exec) is unavailable"
                    .to_owned(),
            )
        }
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        Err(
            "Automatic git/gh/ssh is disabled for shared repositories on this platform: kernel no-exec sandbox is unavailable"
                .to_owned(),
        )
    }
}

/// Marks (or clears) this process fail-closed for `git`, `gh`, and `ssh`
/// executable resolution when `<root>/sandboxed-checkouts.json` could not be
/// read or parsed (self-healing once a subsequent read succeeds and registers
/// its entries).
pub fn set_shared_workspaces_fail_closed(failed: bool) {
    SHARED_WORKSPACES_FAIL_CLOSED.store(failed, Ordering::Release);
}

pub fn has_shared_workspaces() -> bool {
    !SHARED_WORKSPACES.lock().is_empty()
}

pub fn is_shared_workspaces_fail_closed() -> bool {
    SHARED_WORKSPACES_FAIL_CLOSED.load(Ordering::Acquire)
}

/// Returns the registered shared workspace root whose canonical, unresolved,
/// or home-relative (`~/…`, `$HOME/…`, `${HOME}/…`) path appears as a
/// path-boundary-terminated token in `value`, if any (rejecting filename
/// continuations like sibling `project-wt2` while still matching shell
/// operators such as `&&`, `|`, `>`, and `*`).
pub fn string_mentions_any_shared_workspace(value: &str) -> Option<PathBuf> {
    if value.is_empty() {
        return None;
    }
    let norm = |s: &str| -> String {
        let s = if cfg!(windows) {
            s.replace('\\', "/")
        } else {
            s.to_owned()
        };
        if cfg!(any(target_os = "macos", windows)) {
            s.to_ascii_lowercase()
        } else {
            s
        }
    };
    let haystack = norm(value);
    let homes: Vec<PathBuf> = std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))
        .map(|h| {
            let raw = PathBuf::from(h);
            let canon = canonicalize_clean(&raw);
            if canon == raw {
                vec![raw]
            } else {
                vec![canon, raw]
            }
        })
        .unwrap_or_default();
    let contains_path_token = |needle: &str| -> bool {
        let needle = needle.trim_end_matches('/');
        if needle.is_empty() {
            return false;
        }
        let is_name_char = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.');
        let mut rest = haystack.as_str();
        while let Some(pos) = rest.find(needle) {
            let after = &rest[pos + needle.len()..];
            if after.chars().next().is_none_or(|c| !is_name_char(c)) {
                return true;
            }
            let step = rest[pos..].chars().next().map_or(1, char::len_utf8);
            rest = &rest[pos + step..];
        }
        false
    };
    let matches_ws = |ws: &Path| -> bool {
        let needle = norm(&ws.to_string_lossy());
        if contains_path_token(&needle) {
            return true;
        }
        for home in &homes {
            if let Ok(rel) = ws.strip_prefix(home) {
                let rel_s = norm(&rel.to_string_lossy());
                if !rel_s.is_empty()
                    && [
                        format!("~/{rel_s}"),
                        format!("$home/{rel_s}"),
                        format!("$HOME/{rel_s}"),
                        format!("${{home}}/{rel_s}"),
                        format!("${{HOME}}/{rel_s}"),
                    ]
                    .iter()
                    .any(|cand| contains_path_token(&norm(cand)))
                {
                    return true;
                }
            }
        }
        false
    };
    for ws in SHARED_WORKSPACES.lock().iter() {
        if matches_ws(ws) {
            return Some(ws.clone());
        }
    }
    for ws in SHARED_WORKSPACE_RAW.lock().iter() {
        if matches_ws(ws) {
            return Some(ws.clone());
        }
    }
    None
}

#[cfg(target_os = "linux")]
const LANDLOCK_ACCESS_FS_EXECUTE: u64 = 1 << 0;
#[cfg(target_os = "linux")]
const LANDLOCK_ACCESS_FS_REFER: u64 = 1 << 13;
#[cfg(target_os = "linux")]
const LANDLOCK_RULE_PATH_BENEATH: u32 = 1;

#[cfg(target_os = "linux")]
#[repr(C)]
struct LandlockRulesetAttrV1 {
    handled_access_fs: u64,
}

#[cfg(target_os = "linux")]
#[repr(C, packed)]
struct LandlockPathBeneathAttr {
    allowed_access: u64,
    parent_fd: i32,
}

/// Computes the filesystem complement `ROOT \ deny_roots` for Linux Landlock
/// `LANDLOCK_ACCESS_FS_EXECUTE`: walks every ancestor directory from `/` down
/// to each denied shared workspace root's parent and returns every immediate
/// sibling entry that neither is an ancestor of nor overlaps any denied root.
/// Mirrors macOS Seatbelt's `(allow default) (deny process-exec* (subpath …))`
/// so unshared repo hooks, Iroh SSH proxies, and user helpers stay executable
/// while everything inside registered shared workspaces gets `EACCES`.
///
/// Known limits of Landlock's ruleset model: entries (files or directories)
/// created beneath an ancestor after ruleset construction inherit only `REFER`
/// (failing closed on execution for that process), regular-file rules attach
/// to the inode (so hard-linking an already-executable ancestor-level file
/// into a shared workspace keeps its inode executable), reparenting a loose
/// file directly from an ancestor directory into a child subtree returns
/// `EXDEV` (just like shared-to-unshared reparents), and a bind-mount alias of
/// a shared workspace mounted elsewhere in the tree remains executable because
/// canonicalization does not resolve bind mounts.
#[cfg(target_os = "linux")]
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct ComplementEntry {
    cpath: std::ffi::CString,
    dev: u64,
    ino: u64,
}

#[cfg(target_os = "linux")]
struct ComplementCollection {
    entries: Vec<ComplementEntry>,
    cacheable: bool,
}

#[cfg(target_os = "linux")]
fn linux_exec_complement_entries_for_ancestors(
    denies: &[PathBuf],
    ancestors: &BTreeSet<PathBuf>,
) -> std::io::Result<ComplementCollection> {
    use std::io::ErrorKind;
    use std::os::unix::{ffi::OsStrExt as _, fs::MetadataExt as _};
    if denies.is_empty() {
        let meta = std::fs::metadata("/")?;
        return Ok(ComplementCollection {
            entries: vec![ComplementEntry {
                cpath: std::ffi::CString::new("/").expect("static path has no NUL"),
                dev: meta.dev(),
                ino: meta.ino(),
            }],
            cacheable: true,
        });
    }
    let mut allowed = BTreeSet::new();
    let mut cacheable = true;
    for dir in ancestors {
        let entries = match std::fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(err) if err.kind() == ErrorKind::PermissionDenied => continue,
            Err(err) if matches!(err.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => {
                cacheable = false;
                continue;
            }
            Err(err) => return Err(err),
        };
        for entry in entries {
            let entry = entry?;
            let p = entry.path();
            if ancestors.contains(&p) {
                continue;
            }
            let ft = entry.file_type().ok();
            let is_symlink = ft.as_ref().is_none_or(std::fs::FileType::is_symlink);
            let canon = if is_symlink {
                canonicalize_clean(&p)
            } else {
                p.clone()
            };
            if ancestors.contains(&canon)
                || denies
                    .iter()
                    .any(|d| path_inside(&p, d) || path_inside(&canon, d) || path_inside(d, &canon))
            {
                continue;
            }
            let meta = match std::fs::metadata(&canon) {
                Ok(meta) => meta,
                Err(err)
                    if err.kind() == ErrorKind::PermissionDenied
                        || err.raw_os_error() == Some(nix::libc::ELOOP) =>
                {
                    continue;
                }
                Err(err)
                    if matches!(err.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) =>
                {
                    // A dangling symlink has no executable target permanently;
                    // a vanishing regular entry raced `read_dir` and must not
                    // poison the cache.
                    if !is_symlink {
                        cacheable = false;
                    }
                    continue;
                }
                Err(err) => return Err(err),
            };
            if meta.is_dir() || meta.is_file() {
                allowed.insert((canon, meta.dev(), meta.ino()));
            }
        }
    }
    let entries = allowed
        .into_iter()
        .filter_map(|(p, dev, ino)| {
            std::ffi::CString::new(p.as_os_str().as_bytes())
                .ok()
                .map(|cpath| ComplementEntry { cpath, dev, ino })
        })
        .collect();
    Ok(ComplementCollection { entries, cacheable })
}

#[cfg(target_os = "linux")]
fn linux_exec_complement_entries(deny_roots: &[PathBuf]) -> std::io::Result<ComplementCollection> {
    let denies: Vec<PathBuf> = deny_roots
        .iter()
        .map(|p| canonicalize_clean(p))
        .filter(|p| p.is_absolute() && p != Path::new("/"))
        .collect();
    let ancestors = linux_exec_complement_ancestors(&denies);
    linux_exec_complement_entries_for_ancestors(&denies, &ancestors)
}

#[cfg(target_os = "linux")]
const LANDLOCK_LOCK_FILENAME: &str = "river-pilot-landlock.lock";
#[cfg(target_os = "linux")]
const LANDLOCK_FLOCK_TIMEOUT: Duration = Duration::from_secs(10);

#[cfg(target_os = "linux")]
fn trim_trailing_slashes(path: &Path) -> PathBuf {
    use std::os::unix::ffi::OsStrExt as _;
    let bytes = path.as_os_str().as_bytes();
    let mut end = bytes.len();
    while end > 1 && bytes[end - 1] == b'/' {
        end -= 1;
    }
    PathBuf::from(OsString::from_vec(bytes[..end].to_vec()))
}

#[cfg(target_os = "linux")]
fn is_usable_owned_dir(path: &Path, euid: u32, require_private_mode: bool) -> bool {
    use std::os::unix::fs::MetadataExt as _;
    let trimmed = trim_trailing_slashes(path);
    if trimmed == Path::new("/") {
        return false;
    }
    let Ok(meta) = std::fs::symlink_metadata(&trimmed) else {
        return false;
    };
    if meta.file_type().is_symlink() || !meta.is_dir() || meta.uid() != euid {
        return false;
    }
    let mode = meta.mode() & 0o7777;
    if require_private_mode {
        (mode & 0o077) == 0
    } else {
        (mode & 0o002) == 0
    }
}

#[cfg(target_os = "linux")]
fn ensure_private_lock_dir(dir: &Path, euid: u32) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt as _;

    let mut builder = std::fs::DirBuilder::new();
    builder.mode(0o700);
    match builder.create(dir) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(err) => return Err(err),
    }
    if !is_usable_owned_dir(dir, euid, true) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!(
                "Landlock lock directory {} is not a safe directory owned by uid {euid}",
                dir.display()
            ),
        ));
    }
    Ok(())
}

/// Stable UID-scoped path for the cross-process Landlock serialization lock
/// file, independent of per-profile `XDG_RUNTIME_DIR`, `XDG_DATA_HOME`, `HOME`,
/// or `RIVER_PILOT_HOME` overrides so every River Pilot process under the same
/// Linux UID (daemon, CLI, or side-by-side profile) serializes Landlock ruleset
/// builds on the exact same inode.
#[cfg(target_os = "linux")]
fn linux_landlock_lock_path() -> std::io::Result<PathBuf> {
    // SAFETY: `geteuid` and `getuid` have no preconditions and cannot fail.
    let euid = unsafe { nix::libc::geteuid() };
    let user_runtime = if euid == unsafe { nix::libc::getuid() } {
        crate::isolation::user_runtime_dir()
    } else {
        PathBuf::from(format!("/run/user/{euid}"))
    };
    if user_runtime.is_absolute() {
        let trimmed = trim_trailing_slashes(&user_runtime);
        if is_usable_owned_dir(&trimmed, euid, false) {
            return Ok(trimmed.join(LANDLOCK_LOCK_FILENAME));
        }
    }

    let fallback = PathBuf::from(format!("/tmp/river-pilot-landlock-{euid}"));
    ensure_private_lock_dir(&fallback, euid)?;
    Ok(fallback.join(LANDLOCK_LOCK_FILENAME))
}

/// Opens (or creates `0600` without following symlinks) the Landlock
/// serialization lock file at `path`. The file is intentionally never unlinked
/// so concurrent processes always `flock(2)` the same inode.
#[cfg(target_os = "linux")]
fn open_landlock_lock_file_at(path: &Path) -> std::io::Result<std::os::unix::io::OwnedFd> {
    use std::os::unix::{
        ffi::OsStrExt as _,
        io::{AsRawFd as _, FromRawFd as _},
    };

    let cpath = std::ffi::CString::new(path.as_os_str().as_bytes()).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "Landlock lock path contains interior NUL byte",
        )
    })?;
    // SAFETY: `geteuid` has no preconditions and cannot fail.
    let euid = unsafe { nix::libc::geteuid() };
    // SAFETY: `cpath` is a valid NUL-terminated path; `O_CREAT | O_RDWR |
    // O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK` refuses symlinks, avoids blocking
    // on FIFOs/devices, creates owner-only lock files, and closes on `exec`.
    let fd = unsafe {
        nix::libc::open(
            cpath.as_ptr(),
            nix::libc::O_CREAT
                | nix::libc::O_RDWR
                | nix::libc::O_NOFOLLOW
                | nix::libc::O_CLOEXEC
                | nix::libc::O_NONBLOCK,
            0o600 as nix::libc::c_uint,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `fd` is a newly opened descriptor owned exclusively here.
    let owned = unsafe { std::os::unix::io::OwnedFd::from_raw_fd(fd) };
    // SAFETY: `fstat` writes into zero-initialized stack storage.
    let mut st: nix::libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { nix::libc::fstat(owned.as_raw_fd(), &raw mut st) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    if (st.st_mode & nix::libc::S_IFMT) != nix::libc::S_IFREG {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!(
                "Landlock lock path {} is not a regular file",
                path.display()
            ),
        ));
    }
    if st.st_uid != euid {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!(
                "Landlock lock file {} is owned by uid {}, expected {euid}",
                path.display(),
                st.st_uid
            ),
        ));
    }
    if (st.st_mode & 0o7777) != 0o600 {
        // SAFETY: `owned` is an open regular file owned by `euid`.
        if unsafe { nix::libc::fchmod(owned.as_raw_fd(), 0o600) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    Ok(owned)
}

#[cfg(target_os = "linux")]
fn open_linux_landlock_lock_fd() -> std::io::Result<std::os::unix::io::OwnedFd> {
    let path = linux_landlock_lock_path()?;
    open_landlock_lock_file_at(&path)
}

#[cfg(target_os = "linux")]
fn flock_try_exclusive(fd: std::os::unix::io::RawFd) -> std::io::Result<bool> {
    loop {
        // SAFETY: `flock(2)` operates on open `fd` with non-blocking flag.
        if unsafe { nix::libc::flock(fd, nix::libc::LOCK_EX | nix::libc::LOCK_NB) } == 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(nix::libc::EINTR) {
            continue;
        }
        if err.kind() == std::io::ErrorKind::WouldBlock {
            return Ok(false);
        }
        return Err(err);
    }
}

#[cfg(target_os = "linux")]
fn flock_unlock_retry(fd: std::os::unix::io::RawFd) -> std::io::Result<()> {
    loop {
        // SAFETY: `flock(2)` operates on open `fd`.
        if unsafe { nix::libc::flock(fd, nix::libc::LOCK_UN) } == 0 {
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() != Some(nix::libc::EINTR) {
            return Err(err);
        }
    }
}

#[cfg(target_os = "linux")]
fn flock_exclusive_bounded<S: LandlockSyscalls>(
    sys: &S,
    fd: std::os::unix::io::RawFd,
    timeout: Duration,
) -> std::io::Result<()> {
    let deadline = std::time::Instant::now() + timeout;
    let mut backoff = Duration::from_millis(1);
    loop {
        if sys.try_flock_exclusive(fd)? {
            return Ok(());
        }
        let now = std::time::Instant::now();
        if now >= deadline {
            return Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "timed out waiting for Linux Landlock serialization lock",
            ));
        }
        std::thread::sleep(backoff.min(deadline - now));
        backoff = (backoff * 2).min(Duration::from_millis(25));
    }
}

#[cfg(target_os = "linux")]
trait LandlockSyscalls {
    fn prctl_no_new_privs(&self) -> std::io::Result<()>;
    fn try_flock_exclusive(&self, fd: std::os::unix::io::RawFd) -> std::io::Result<bool>;
    fn flock_unlock(&self, fd: std::os::unix::io::RawFd) -> std::io::Result<()>;
    fn create_ruleset(&self, handled_access_fs: u64) -> std::io::Result<std::os::unix::io::RawFd>;
    fn open_path(&self, cpath: &std::ffi::CStr) -> std::io::Result<std::os::unix::io::RawFd>;
    fn fstat_mode(&self, fd: std::os::unix::io::RawFd) -> std::io::Result<nix::libc::mode_t>;
    fn add_path_beneath_rule(
        &self,
        ruleset_fd: std::os::unix::io::RawFd,
        allowed_access: u64,
        parent_fd: std::os::unix::io::RawFd,
    ) -> std::io::Result<()>;
    fn restrict_self(&self, ruleset_fd: std::os::unix::io::RawFd) -> std::io::Result<()>;
    fn close(&self, fd: std::os::unix::io::RawFd);
}

#[cfg(target_os = "linux")]
struct KernelLandlock;

#[cfg(target_os = "linux")]
impl LandlockSyscalls for KernelLandlock {
    fn prctl_no_new_privs(&self) -> std::io::Result<()> {
        // SAFETY: `prctl(PR_SET_NO_NEW_PRIVS, 1)` is async-signal-safe.
        if unsafe { nix::libc::prctl(nix::libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }

    fn try_flock_exclusive(&self, fd: std::os::unix::io::RawFd) -> std::io::Result<bool> {
        flock_try_exclusive(fd)
    }

    fn flock_unlock(&self, fd: std::os::unix::io::RawFd) -> std::io::Result<()> {
        flock_unlock_retry(fd)
    }

    fn create_ruleset(&self, handled_access_fs: u64) -> std::io::Result<std::os::unix::io::RawFd> {
        let attr = LandlockRulesetAttrV1 { handled_access_fs };
        // SAFETY: stack struct pointer valid for the syscall duration; async-signal-safe.
        let ruleset_fd = unsafe {
            nix::libc::syscall(
                nix::libc::SYS_landlock_create_ruleset,
                (&raw const attr).cast::<nix::libc::c_void>(),
                std::mem::size_of::<LandlockRulesetAttrV1>(),
                0u32,
            ) as std::os::unix::io::RawFd
        };
        if ruleset_fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(ruleset_fd)
    }

    fn open_path(&self, cpath: &std::ffi::CStr) -> std::io::Result<std::os::unix::io::RawFd> {
        // SAFETY: `cpath` is NUL-terminated; `open(2)` is async-signal-safe.
        let fd =
            unsafe { nix::libc::open(cpath.as_ptr(), nix::libc::O_PATH | nix::libc::O_CLOEXEC) };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(fd)
    }

    fn fstat_mode(&self, fd: std::os::unix::io::RawFd) -> std::io::Result<nix::libc::mode_t> {
        // SAFETY: zero-initialized stack `stat` buffer; `fstat(2)` is async-signal-safe.
        let mut st: nix::libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { nix::libc::fstat(fd, &raw mut st) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(st.st_mode)
    }

    fn add_path_beneath_rule(
        &self,
        ruleset_fd: std::os::unix::io::RawFd,
        allowed_access: u64,
        parent_fd: std::os::unix::io::RawFd,
    ) -> std::io::Result<()> {
        let rule = LandlockPathBeneathAttr {
            allowed_access,
            parent_fd,
        };
        // SAFETY: stack struct pointer valid for the syscall duration; async-signal-safe.
        let rc = unsafe {
            nix::libc::syscall(
                nix::libc::SYS_landlock_add_rule,
                ruleset_fd,
                LANDLOCK_RULE_PATH_BENEATH,
                (&raw const rule).cast::<nix::libc::c_void>(),
                0u32,
            )
        };
        if rc != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }

    fn restrict_self(&self, ruleset_fd: std::os::unix::io::RawFd) -> std::io::Result<()> {
        // SAFETY: `landlock_restrict_self` is async-signal-safe.
        let rc =
            unsafe { nix::libc::syscall(nix::libc::SYS_landlock_restrict_self, ruleset_fd, 0u32) };
        if rc != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }

    fn close(&self, fd: std::os::unix::io::RawFd) {
        // SAFETY: `close(2)` is async-signal-safe.
        let _ = unsafe { nix::libc::close(fd) };
    }
}

#[cfg(target_os = "linux")]
struct FlockGuard<'a, S: LandlockSyscalls> {
    sys: &'a S,
    fd: std::os::unix::io::RawFd,
}

#[cfg(target_os = "linux")]
impl<S: LandlockSyscalls> Drop for FlockGuard<'_, S> {
    fn drop(&mut self) {
        let _ = self.sys.flock_unlock(self.fd);
    }
}

#[cfg(target_os = "linux")]
#[derive(Clone, Debug, PartialEq, Eq)]
struct AncestorStat {
    dev: u64,
    ino: u64,
    size: u64,
    nlink: u64,
    mtime: i64,
    mtime_nsec: i64,
    ctime: i64,
    ctime_nsec: i64,
}

#[cfg(target_os = "linux")]
#[derive(Clone, Debug, PartialEq, Eq)]
struct LandlockCacheKey {
    denies: Vec<PathBuf>,
    ancestors: Vec<(PathBuf, Option<AncestorStat>)>,
}

#[cfg(target_os = "linux")]
fn linux_exec_complement_ancestors(denies: &[PathBuf]) -> BTreeSet<PathBuf> {
    let mut ancestors = BTreeSet::new();
    for d in denies {
        let mut cur = d.parent();
        while let Some(a) = cur {
            ancestors.insert(a.to_path_buf());
            cur = a.parent();
        }
    }
    ancestors
}

#[cfg(target_os = "linux")]
fn snapshot_landlock_cache_key_for_ancestors(
    denies: Vec<PathBuf>,
    ancestors: &BTreeSet<PathBuf>,
) -> LandlockCacheKey {
    use std::os::unix::fs::MetadataExt as _;
    let ancestors = ancestors
        .iter()
        .map(|dir| {
            let stat = std::fs::metadata(dir).ok().map(|meta| AncestorStat {
                dev: meta.dev(),
                ino: meta.ino(),
                size: meta.size(),
                nlink: meta.nlink(),
                mtime: meta.mtime(),
                mtime_nsec: meta.mtime_nsec(),
                ctime: meta.ctime(),
                ctime_nsec: meta.ctime_nsec(),
            });
            (dir.clone(), stat)
        })
        .collect();
    LandlockCacheKey { denies, ancestors }
}

#[cfg(target_os = "linux")]
fn snapshot_landlock_cache_key(deny_roots: &[PathBuf]) -> LandlockCacheKey {
    let denies: Vec<PathBuf> = deny_roots
        .iter()
        .map(|p| canonicalize_clean(p))
        .filter(|p| p.is_absolute() && p != Path::new("/"))
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    let ancestors = linux_exec_complement_ancestors(&denies);
    snapshot_landlock_cache_key_for_ancestors(denies, &ancestors)
}

/// Returns `true` when any ancestor directory's `mtime` or `ctime` sits within
/// one coarse filesystem timestamp tick of `built_at` (50 ms for sub-second
/// clocks, or 1 s when `nsec == 0` for 1-second filesystems such as vfat or
/// 128-byte-inode ext4), so a same-tick create or atomic rename cannot hide
/// behind an unchanged directory `stat`.
#[cfg(target_os = "linux")]
fn has_racy_ancestor(key: &LandlockCacheKey, built_at: std::time::SystemTime) -> bool {
    const COARSE_SUBSEC_WINDOW: Duration = Duration::from_millis(50);
    const ONE_SEC_WINDOW: Duration = Duration::from_secs(1);
    let within_window = |secs: i64, nsecs: i64| -> bool {
        let (Ok(s), Ok(ns)) = (u64::try_from(secs), u32::try_from(nsecs)) else {
            return false;
        };
        let window = if ns == 0 {
            ONE_SEC_WINDOW
        } else {
            COARSE_SUBSEC_WINDOW
        };
        let ts = std::time::UNIX_EPOCH + Duration::new(s, ns);
        built_at.duration_since(ts).is_ok_and(|d| d < window)
            || ts.duration_since(built_at).is_ok_and(|d| d < window)
    };
    key.ancestors.iter().any(|(_, stat)| {
        stat.as_ref().is_some_and(|s| {
            within_window(s.mtime, s.mtime_nsec) || within_window(s.ctime, s.ctime_nsec)
        })
    })
}

/// Builds a Linux Landlock ABI >= 2 (`EXECUTE | REFER`) ruleset fd for
/// `entries` under a bounded exclusive `flock(2)` on `lock_fd`, without
/// restricting the calling process. Opens/closes one `O_PATH | O_CLOEXEC`
/// descriptor at a time so peak fd usage is O(1). Returns `(ruleset_fd,
/// cacheable)`: transient errors (`EMFILE`, `ENFILE`, `EIO`, `fstat` failure,
/// etc.) reject the build instead of silently omitting allow rules, and a
/// vanished entry (`ENOENT`/`ENOTDIR`) marks `cacheable = false` so the
/// ruleset is never cached. The returned descriptor carries `O_CLOEXEC` (set
/// by `landlock_create_ruleset`).
#[cfg(target_os = "linux")]
fn build_linux_landlock_ruleset_with<S: LandlockSyscalls>(
    sys: &S,
    entries: &[ComplementEntry],
    lock_fd: std::os::unix::io::RawFd,
    lock_timeout: Duration,
) -> std::io::Result<(std::os::unix::io::RawFd, bool)> {
    use std::io::ErrorKind;

    flock_exclusive_bounded(sys, lock_fd, lock_timeout)?;
    let _lock_guard = FlockGuard { sys, fd: lock_fd };

    let ruleset_fd = sys.create_ruleset(LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_REFER)?;
    let root_fd = match sys.open_path(c"/") {
        Ok(fd) => fd,
        Err(err) => {
            sys.close(ruleset_fd);
            return Err(err);
        }
    };
    let root_res = sys.add_path_beneath_rule(ruleset_fd, LANDLOCK_ACCESS_FS_REFER, root_fd);
    sys.close(root_fd);
    if let Err(err) = root_res {
        sys.close(ruleset_fd);
        return Err(err);
    }
    let mut cacheable = true;
    for entry in entries {
        let fd = match sys.open_path(entry.cpath.as_c_str()) {
            Ok(fd) => fd,
            Err(err)
                if err.kind() == ErrorKind::PermissionDenied
                    || err.raw_os_error() == Some(nix::libc::ELOOP) =>
            {
                continue;
            }
            Err(err) if matches!(err.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => {
                cacheable = false;
                continue;
            }
            Err(err) => {
                sys.close(ruleset_fd);
                return Err(err);
            }
        };
        let mode = match sys.fstat_mode(fd) {
            Ok(mode) => mode,
            Err(err) => {
                sys.close(fd);
                sys.close(ruleset_fd);
                return Err(err);
            }
        };
        let allowed_access = match mode & nix::libc::S_IFMT {
            nix::libc::S_IFDIR => LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_REFER,
            nix::libc::S_IFREG => LANDLOCK_ACCESS_FS_EXECUTE,
            _ => {
                sys.close(fd);
                continue;
            }
        };
        let res = sys.add_path_beneath_rule(ruleset_fd, allowed_access, fd);
        sys.close(fd);
        if let Err(err) = res {
            sys.close(ruleset_fd);
            return Err(err);
        }
    }
    Ok((ruleset_fd, cacheable))
}

/// Async-signal-safe per-child Landlock confinement run inside `pre_exec`:
/// calls only `prctl(PR_SET_NO_NEW_PRIVS, 1)` and `landlock_restrict_self`
/// on the pre-built cached `ruleset_fd` (zero allocation, zero locks, zero
/// logging, zero `landlock_add_rule` / `get_inode_object` calls).
#[cfg(target_os = "linux")]
fn apply_linux_landlock_restrict_self_with<S: LandlockSyscalls>(
    sys: &S,
    ruleset_fd: std::os::unix::io::RawFd,
) -> std::io::Result<()> {
    sys.prctl_no_new_privs()?;
    sys.restrict_self(ruleset_fd)
}

#[cfg(target_os = "linux")]
fn apply_linux_landlock_restrict_self(ruleset_fd: std::os::unix::io::RawFd) -> std::io::Result<()> {
    apply_linux_landlock_restrict_self_with(&KernelLandlock, ruleset_fd)
}

/// Legacy upgrade-compat entry point used solely by `tool_parent`'s
/// `--river-pilot-no-exec-sandbox` handler when a pre-upgrade Linux daemon
/// spawns the updated binary before restarting.
#[cfg(target_os = "linux")]
pub(crate) fn apply_linux_landlock_no_exec_denies_compat(
    deny_roots: &[PathBuf],
) -> std::io::Result<()> {
    use std::os::unix::io::{AsRawFd as _, FromRawFd as _};
    let collection = linux_exec_complement_entries(deny_roots)?;
    let lock_fd = open_linux_landlock_lock_fd()?;
    let (raw_ruleset_fd, _) = build_linux_landlock_ruleset_with(
        &KernelLandlock,
        &collection.entries,
        lock_fd.as_raw_fd(),
        LANDLOCK_FLOCK_TIMEOUT,
    )?;
    drop(lock_fd);
    // SAFETY: `raw_ruleset_fd` is newly returned by `landlock_create_ruleset`.
    let ruleset = unsafe { std::os::unix::io::OwnedFd::from_raw_fd(raw_ruleset_fd) };
    let res = apply_linux_landlock_restrict_self(ruleset.as_raw_fd());
    drop(ruleset);
    res
}

#[cfg(target_os = "linux")]
struct CachedLandlockRuleset<R> {
    key: LandlockCacheKey,
    complement_entries: Vec<ComplementEntry>,
    built_at: std::time::SystemTime,
    reusable: bool,
    ruleset: std::sync::Arc<R>,
}

#[cfg(target_os = "linux")]
struct LandlockRulesetCache<R> {
    entry: Mutex<Option<CachedLandlockRuleset<R>>>,
    build: Mutex<()>,
}

#[cfg(target_os = "linux")]
impl<R> LandlockRulesetCache<R> {
    const fn new() -> Self {
        Self {
            entry: Mutex::new(None),
            build: Mutex::new(()),
        }
    }
}

#[cfg(target_os = "linux")]
static CACHED_LANDLOCK_RULESET: LandlockRulesetCache<std::os::unix::io::OwnedFd> =
    LandlockRulesetCache::new();

#[cfg(all(test, target_os = "linux"))]
static LANDLOCK_PRE_EXEC_ATTACHED: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

/// Returns a cached Landlock ruleset fd for `(deny_roots, ancestor stats)`,
/// rebuilding under the cross-process `flock` only when the deny-set, an
/// ancestor directory's metadata, or a racy ancestor's `(path, dev, ino)`
/// complement entries change.
///
/// The cache mutex (`cache.entry`) is held only for short in-memory lookups and
/// pointer swaps (never across `read_dir`, `flock`, or Landlock syscalls). The
/// previous `Arc` stays alive in `cache.entry` while the replacement ruleset is
/// built under `cache.build` + `flock`, keeping shared inodes (`/`, `/usr`, …)
/// at `object->usage >= 1` across child exits and rebuilds so `release_inode()`
/// does not race `get_inode_object()` on retained inodes (only inodes removed
/// from the complement during a rare rebuild can reach usage 0 once their last
/// referencing child exits).
#[cfg(target_os = "linux")]
#[expect(
    clippy::too_many_arguments,
    reason = "internal Landlock cache helper parameterized for deterministic fake-syscall and ancestor-scoped tests"
)]
fn get_or_build_cached_ruleset<S, R>(
    cache: &LandlockRulesetCache<R>,
    sys: &S,
    deny_roots: &[PathBuf],
    lock_timeout: Duration,
    snapshot_key: impl Fn(&[PathBuf]) -> LandlockCacheKey,
    collect_entries: impl Fn(&[PathBuf]) -> std::io::Result<ComplementCollection>,
    open_lock: impl FnOnce() -> std::io::Result<std::os::unix::io::OwnedFd>,
    wrap_fd: impl FnOnce(std::os::unix::io::RawFd) -> R,
) -> std::io::Result<std::sync::Arc<R>>
where
    S: LandlockSyscalls,
{
    use std::os::unix::io::AsRawFd as _;

    let key = snapshot_key(deny_roots);
    let racy_check = {
        let guard = cache.entry.lock();
        if let Some(entry) = guard.as_ref()
            && entry.reusable
            && entry.key == key
        {
            if !has_racy_ancestor(&entry.key, entry.built_at) {
                return Ok(std::sync::Arc::clone(&entry.ruleset));
            }
            Some((
                entry.complement_entries.clone(),
                std::sync::Arc::clone(&entry.ruleset),
            ))
        } else {
            None
        }
    };
    if let Some((cached_entries, cached_ruleset)) = racy_check {
        let now = std::time::SystemTime::now();
        if let Ok(current) = collect_entries(&key.denies)
            && current.cacheable
            && current.entries == cached_entries
        {
            if !has_racy_ancestor(&key, now) {
                let mut guard = cache.entry.lock();
                if let Some(entry) = guard.as_mut()
                    && entry.reusable
                    && entry.key == key
                {
                    entry.built_at = now;
                }
            }
            return Ok(cached_ruleset);
        }
    }

    let deadline = std::time::Instant::now() + lock_timeout;
    let Some(_build_guard) = cache.build.try_lock_until(deadline) else {
        return Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "timed out waiting for Linux Landlock ruleset build",
        ));
    };
    // Re-snapshot strictly BEFORE `read_dir` (`collect_entries`) so any
    // concurrent create or atomic rename during rebuild leaves newer metadata
    // on disk and triggers a rebuild on the next spawn.
    let key = snapshot_key(deny_roots);
    let built_at = std::time::SystemTime::now();
    {
        let guard = cache.entry.lock();
        if let Some(entry) = guard.as_ref()
            && entry.reusable
            && entry.key == key
            && !has_racy_ancestor(&entry.key, entry.built_at)
        {
            return Ok(std::sync::Arc::clone(&entry.ruleset));
        }
    }
    let collection = collect_entries(&key.denies)?;
    if collection.cacheable {
        let guard = cache.entry.lock();
        if let Some(entry) = guard.as_ref()
            && entry.reusable
            && entry.key == key
            && entry.complement_entries == collection.entries
        {
            return Ok(std::sync::Arc::clone(&entry.ruleset));
        }
    }
    let lock_fd = open_lock()?;
    let remaining = deadline.saturating_duration_since(std::time::Instant::now());
    // Previous `Arc<R>` stays alive in `cache.entry` until after `new_ruleset`
    // is built and swapped in so shared inodes never drop to usage 0 during
    // `landlock_add_rule`.
    let (raw_ruleset_fd, build_cacheable) = build_linux_landlock_ruleset_with(
        sys,
        &collection.entries,
        lock_fd.as_raw_fd(),
        remaining,
    )?;
    drop(lock_fd);
    let new_ruleset = std::sync::Arc::new(wrap_fd(raw_ruleset_fd));
    // Always install via `replace` (never leave `cache.entry` empty), even when
    // `reusable == false` (e.g. an entry vanished mid-scan with ENOENT): the
    // retained `Arc<R>` keeps shared inodes pinned at `usage >= 1` across child
    // exits while `reusable == false` forces the next spawn to rebuild with
    // overlap.
    let old_entry = cache.entry.lock().replace(CachedLandlockRuleset {
        key,
        complement_entries: collection.entries,
        built_at,
        reusable: collection.cacheable && build_cacheable,
        ruleset: std::sync::Arc::clone(&new_ruleset),
    });
    drop(old_entry);
    Ok(new_ruleset)
}

#[cfg(target_os = "linux")]
fn get_or_build_linux_landlock_ruleset(
    deny_roots: &[PathBuf],
) -> std::io::Result<std::sync::Arc<std::os::unix::io::OwnedFd>> {
    use std::os::unix::io::FromRawFd as _;
    get_or_build_cached_ruleset(
        &CACHED_LANDLOCK_RULESET,
        &KernelLandlock,
        deny_roots,
        LANDLOCK_FLOCK_TIMEOUT,
        snapshot_landlock_cache_key,
        linux_exec_complement_entries,
        open_linux_landlock_lock_fd,
        |fd| {
            // SAFETY: `fd` was freshly returned by `SYS_landlock_create_ruleset`
            // with `O_CLOEXEC` and is owned exclusively here.
            unsafe { std::os::unix::io::OwnedFd::from_raw_fd(fd) }
        },
    )
}

#[cfg(target_os = "linux")]
async fn prepare_linux_landlock_ruleset_async(
    program: &OsStr,
) -> Result<Option<std::sync::Arc<std::os::unix::io::OwnedFd>>> {
    if !has_shared_workspaces() || kernel_no_exec_supported().is_err() {
        return Ok(None);
    }
    let denies: Vec<PathBuf> = SHARED_WORKSPACES.lock().iter().cloned().collect();
    let program_name = program.to_string_lossy().into_owned();
    let ruleset =
        tokio::task::spawn_blocking(move || get_or_build_linux_landlock_ruleset(&denies))
            .await
            .context("Linux Landlock ruleset preparation task panicked")?
            .with_context(|| {
                format!(
                    "Automatic git/gh/ssh is disabled while shared workspaces are active: failed to prepare Linux Landlock ruleset for `{program_name}`"
                )
            })?;
    Ok(Some(ruleset))
}

#[cfg(target_os = "linux")]
fn prepare_linux_landlock_ruleset_blocking(
    program: &OsStr,
) -> Result<Option<std::sync::Arc<std::os::unix::io::OwnedFd>>> {
    if !has_shared_workspaces() || kernel_no_exec_supported().is_err() {
        return Ok(None);
    }
    let denies: Vec<PathBuf> = SHARED_WORKSPACES.lock().iter().cloned().collect();
    let ruleset = get_or_build_linux_landlock_ruleset(&denies).with_context(|| {
        format!(
            "Automatic git/gh/ssh is disabled while shared workspaces are active: failed to prepare Linux Landlock ruleset for `{}`",
            program.to_string_lossy()
        )
    })?;
    Ok(Some(ruleset))
}

#[cfg(target_os = "macos")]
fn macos_no_exec_profile() -> String {
    let escape = |p: &Path| {
        p.to_string_lossy()
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
    };
    let mut subpaths = BTreeSet::new();
    for ws in SHARED_WORKSPACES.lock().iter() {
        subpaths.insert(escape(ws));
    }
    for ws in SHARED_WORKSPACE_RAW.lock().iter() {
        subpaths.insert(escape(ws));
    }
    let mut profile = String::from("(version 1)\n(allow default)\n");
    for sp in subpaths {
        profile.push_str(&format!("(deny process-exec* (subpath \"{sp}\"))\n"));
    }
    profile
}

fn sanitized_child_path(base: Option<&OsStr>) -> Option<OsString> {
    let shared: Vec<PathBuf> = SHARED_WORKSPACES.lock().iter().cloned().collect();
    if shared.is_empty() {
        return base.map(OsStr::to_os_string);
    }
    let inherited;
    let raw = match base {
        Some(p) => p,
        None => {
            inherited = std::env::var_os("PATH")?;
            inherited.as_os_str()
        }
    };
    let clean: Vec<PathBuf> = std::env::split_paths(raw)
        .filter(|dir| dir.is_absolute() && symlink_chain_hits_shared(dir).is_none())
        .collect();
    std::env::join_paths(clean).ok()
}

pub fn canonicalize_clean(path: &Path) -> PathBuf {
    let strip = |p: PathBuf| -> PathBuf {
        #[cfg(windows)]
        {
            if let Some(s) = p.to_str() {
                if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
                    return PathBuf::from(format!(r"\\{rest}"));
                }
                if let Some(rest) = s.strip_prefix(r"\\?\") {
                    return PathBuf::from(rest);
                }
            }
        }
        p
    };
    let mut current = path.to_path_buf();
    for _ in 0..16 {
        let mut probe = current.clone();
        let mut suffix = Vec::new();
        while std::fs::symlink_metadata(&probe).is_err() {
            let Some(name) = probe.file_name() else {
                break;
            };
            suffix.push(name.to_os_string());
            let Some(parent) = probe.parent() else {
                break;
            };
            probe = parent.to_path_buf();
        }
        if let Ok(meta) = std::fs::symlink_metadata(&probe)
            && meta.file_type().is_symlink()
            && let Ok(target) = std::fs::read_link(&probe)
        {
            let mut next = if target.is_absolute() {
                target
            } else {
                probe
                    .parent()
                    .unwrap_or_else(|| Path::new("."))
                    .join(target)
            };
            for part in suffix.into_iter().rev() {
                next.push(part);
            }
            current = next;
            continue;
        }
        let mut resolved = std::fs::canonicalize(&probe).unwrap_or(probe);
        for part in suffix.into_iter().rev() {
            resolved.push(part);
        }
        return strip(resolved);
    }
    strip(current)
}

pub fn path_inside(candidate: &Path, workspace: &Path) -> bool {
    crate::policy::path_starts_with_mode(
        candidate,
        workspace,
        cfg!(any(target_os = "macos", windows)),
    )
}

/// Walks `path` component by component (like kernel `namei`), expanding every
/// directory and file symlink hop (up to 40 expansions) and checking every
/// resolved prefix and final target against `SHARED_WORKSPACES`. This catches
/// both file symlink chains (`/tools/gh -> /shared/gh -> /usr/bin/gh`, even on
/// macOS `/var -> /private/var`) and directory symlink chains
/// (`/tools/bin -> /shared/bin -> /usr/bin`).
fn symlink_chain_hits_shared(path: &Path) -> Option<PathBuf> {
    let mut cur = PathBuf::new();
    let mut queue: std::collections::VecDeque<std::ffi::OsString> = path
        .components()
        .map(|c| c.as_os_str().to_os_string())
        .collect();
    let mut expansions = 0usize;
    let strip = |p: PathBuf| -> PathBuf {
        #[cfg(windows)]
        {
            if let Some(s) = p.to_str() {
                if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
                    return PathBuf::from(format!(r"\\{rest}"));
                }
                if let Some(rest) = s.strip_prefix(r"\\?\") {
                    return PathBuf::from(rest);
                }
            }
        }
        p
    };
    while let Some(part) = queue.pop_front() {
        let p = Path::new(&part);
        if p == Path::new(".") {
            continue;
        }
        if p == Path::new("..") {
            cur.pop();
            continue;
        }
        cur.push(p);
        let cur_clean = strip(cur.clone());
        if let Some(ws) = inside_any_shared_workspace(&cur_clean, &cur_clean) {
            return Some(ws);
        }
        if expansions < 40
            && let Ok(meta) = std::fs::symlink_metadata(&cur)
            && meta.file_type().is_symlink()
            && let Ok(target) = std::fs::read_link(&cur)
        {
            expansions += 1;
            if target.is_absolute() {
                cur = PathBuf::new();
            } else {
                cur.pop();
            }
            let target_parts: Vec<std::ffi::OsString> = target
                .components()
                .map(|c| c.as_os_str().to_os_string())
                .collect();
            for t in target_parts.into_iter().rev() {
                queue.push_front(t);
            }
            continue;
        }
    }
    let final_canon = canonicalize_clean(path);
    inside_any_shared_workspace(path, &final_canon)
}

/// Returns the canonical root of the registered shared workspace containing
/// `path` (or any symlink hop / canonical target of `path`), if any.
pub fn is_path_inside_shared_workspace(path: &Path) -> Option<PathBuf> {
    symlink_chain_hits_shared(path)
}

/// Returns `true` if `path` overlaps any registered shared workspace in either
/// direction (`path` is inside a shared workspace OR a shared workspace is a
/// subdirectory of `path`, e.g. `/repo/src` shared inside `/repo`).
pub fn overlaps_any_shared_workspace(path: &Path) -> bool {
    if symlink_chain_hits_shared(path).is_some() {
        return true;
    }
    let canon = canonicalize_clean(path);
    SHARED_WORKSPACES
        .lock()
        .iter()
        .any(|ws| path_inside(ws, &canon))
}

fn inside_any_shared_workspace(found: &Path, canonical: &Path) -> Option<PathBuf> {
    let shared = SHARED_WORKSPACES.lock();
    for ws in shared.iter() {
        if path_inside(found, ws) || path_inside(canonical, ws) {
            return Some(ws.clone());
        }
    }
    None
}

/// Registers a shared workspace root so pinned `git`, `gh`, and `ssh`
/// executables can never run from inside it through [`command`], [`grouped`],
/// or [`grouped_blocking`]. Skips relative paths, filesystem roots, `.git`
/// metadata directories, `$HOME`, and ancestors of `$HOME` (external writes to
/// those roots are already refused by `validate_confined_workspace_root`).
pub fn register_shared_workspace(root: impl AsRef<Path>) {
    let root = root.as_ref();
    if root.as_os_str().is_empty() || !root.is_absolute() {
        return;
    }
    let canon = canonicalize_clean(root);
    if canon.parent().is_none()
        || canon
            .file_name()
            .is_some_and(|n| n.eq_ignore_ascii_case(".git"))
    {
        return;
    }
    if let Some(home) = std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))
    {
        let canon_home = canonicalize_clean(Path::new(&home));
        if path_inside(&canon_home, &canon) {
            return;
        }
    }
    SHARED_WORKSPACES.lock().insert(canon.clone());
    let mut raw_set = SHARED_WORKSPACE_RAW.lock();
    raw_set.insert(root.to_path_buf());
    // On macOS `/var`, `/tmp`, and `/etc` are symlinks into `/private/*`, so
    // record the unprefixed spelling too for plain substring matching.
    #[cfg(target_os = "macos")]
    if let Some(canon_s) = canon.to_str() {
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] {
            if let Some(rest) = canon_s.strip_prefix(prefix) {
                raw_set.insert(PathBuf::from(format!(
                    "/{}/{rest}",
                    &prefix["/private/".len()..prefix.len() - 1]
                )));
            }
        }
    }
}

fn pinned_tool_slot(program: &OsStr) -> Option<(&'static str, &'static OnceLock<PinnedBinary>)> {
    let s = program.to_str()?;
    #[cfg(windows)]
    {
        if s.eq_ignore_ascii_case("git") || s.eq_ignore_ascii_case("git.exe") {
            return Some(("git", &PINNED_GIT));
        }
        if s.eq_ignore_ascii_case("gh") || s.eq_ignore_ascii_case("gh.exe") {
            return Some(("gh", &PINNED_GH));
        }
    }
    #[cfg(not(windows))]
    {
        if s == "git" {
            return Some(("git", &PINNED_GIT));
        }
        if s == "gh" {
            return Some(("gh", &PINNED_GH));
        }
    }
    None
}

fn find_absolute_on_path(name: &str, search_path: Option<&OsStr>) -> Option<PathBuf> {
    let inherited;
    let raw = match search_path {
        Some(p) => p,
        None => {
            inherited = std::env::var_os("PATH")?;
            inherited.as_os_str()
        }
    };
    let abs_dirs: Vec<PathBuf> = std::env::split_paths(raw)
        .filter(|dir| dir.is_absolute())
        .collect();
    // Resolve once over all absolute PATH directories via `program::find` so
    // `execvp` precedence (including non-shared shebang-less wrappers or
    // non-absolute `#!` scripts where `program::find` returns `None`) is
    // preserved exactly. Then scan directories before `found` (or all
    // directories when `found` is `None`) for any candidate traversing a
    // registered shared workspace so shadowed shared directories never DoS an
    // earlier system binary while earlier shared wrappers are still refused.
    let joined = std::env::join_paths(&abs_dirs).ok()?;
    let found = river_pilot_process::program::find(OsStr::new(name), &joined);
    let stop_dir = found.as_deref().and_then(Path::parent);
    for dir in &abs_dirs {
        #[cfg(windows)]
        let names = [
            format!("{name}.exe"),
            format!("{name}.cmd"),
            format!("{name}.bat"),
            format!("{name}.com"),
            name.to_owned(),
        ];
        #[cfg(not(windows))]
        let names = [name.to_owned()];
        for fname in names {
            let candidate = dir.join(fname);
            if std::fs::symlink_metadata(&candidate).is_ok()
                && symlink_chain_hits_shared(&candidate).is_some()
            {
                return Some(candidate);
            }
        }
        if stop_dir.is_some_and(|sd| sd == dir.as_path()) {
            break;
        }
    }
    found
}

fn resolve_or_pin(
    name: &str,
    slot: &'static OnceLock<PinnedBinary>,
    search_path: Option<&OsStr>,
) -> Option<PinnedBinary> {
    if let Some(pinned) = slot.get() {
        return Some(pinned.clone());
    }
    let found = find_absolute_on_path(name, search_path)?;
    let pinned = PinnedBinary { found };
    // Never pin a refused shared-workspace candidate into the process-wide
    // slot (so fixing PATH recovers without a daemon restart).
    if symlink_chain_hits_shared(&pinned.found).is_some() {
        return Some(pinned);
    }
    // Avoid permanently pinning a pre-login-shell binary (e.g. macOS GUI
    // startup calling `grouped_blocking` before the login shell resolves PATH).
    #[cfg(unix)]
    if LOGIN_SHELL.load(Ordering::Acquire) && SUBPROCESS_PATH.get().is_none() {
        return Some(pinned);
    }
    Some(slot.get_or_init(|| pinned).clone())
}

fn resolve_pinned_program(
    program: &OsStr,
    search_path: Option<&OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Option<PathBuf>> {
    let p = Path::new(program);
    let stem = p.file_stem().and_then(|s| s.to_str());
    let is_git = stem.is_some_and(|s| s.eq_ignore_ascii_case("git"));
    let is_gh = stem.is_some_and(|s| s.eq_ignore_ascii_case("gh"));
    let is_ssh_like = stem.is_some_and(|s| {
        s.eq_ignore_ascii_case("ssh")
            || s.eq_ignore_ascii_case("plink")
            || s.eq_ignore_ascii_case("tortoiseplink")
    });
    let is_explicit_path = p.is_absolute() || p.components().count() > 1;
    let is_guarded = pinned_tool_slot(program).is_some() || is_git || is_gh || is_ssh_like;
    if is_guarded && SHARED_WORKSPACES_FAIL_CLOSED.load(Ordering::Acquire) {
        bail!(
            "Refusing to run `{}`: local team-sharing sandbox records could not be loaded",
            p.display()
        );
    }
    // When no shared workspaces are registered, preserve existing PATH
    // resolution verbatim (including relative/empty PATH entries and zero
    // sandbox/fork overhead).
    if !has_shared_workspaces() {
        return Ok(None);
    }
    let effective_raw = path_override.or(search_path);
    let clean_for_checks = sanitized_child_path(effective_raw);
    let child_path_for_checks = clean_for_checks.as_deref().or(effective_raw);
    if let Some((name, slot)) = pinned_tool_slot(program) {
        let resolved = match path_override {
            Some(explicit) => {
                find_absolute_on_path(name, Some(explicit)).map(|found| PinnedBinary { found })
            }
            None => resolve_or_pin(name, slot, search_path),
        };
        if let Some(pinned) = resolved {
            if let Some(ws) = symlink_chain_hits_shared(&pinned.found) {
                bail!(
                    "Refusing to run `{name}` from inside shared workspace {} ({})",
                    ws.display(),
                    canonicalize_clean(&pinned.found).display()
                );
            }
            return Ok(Some(pinned.found));
        }
        bail!(
            "Refusing to run `{name}`: could not resolve an absolute `{name}` binary on PATH while shared workspaces are active"
        );
    }
    // Restrict explicit-path guarding to `git`, `gh`, and `ssh`-like binaries
    // so unrelated `command()` callers (agent shells, `systemd-run`, desktop
    // updater) are never altered or refused.
    if is_guarded && (is_explicit_path || is_git || is_gh) {
        if let Some(ws) = symlink_chain_hits_shared(p) {
            bail!(
                "Refusing to run `{}` from inside shared workspace {} ({})",
                p.display(),
                ws.display(),
                canonicalize_clean(p).display()
            );
        }
        return Ok(Some(p.to_path_buf()));
    } else if is_ssh_like {
        let name = program.to_string_lossy();
        let resolved = if name.eq_ignore_ascii_case("ssh") && path_override.is_none() {
            resolve_or_pin("ssh", &PINNED_SSH, child_path_for_checks)
        } else {
            find_absolute_on_path(&name, child_path_for_checks).map(|found| PinnedBinary { found })
        };
        if let Some(pinned) = resolved {
            if let Some(ws) = symlink_chain_hits_shared(&pinned.found) {
                bail!(
                    "Refusing to run `{name}` from inside shared workspace {} ({})",
                    ws.display(),
                    canonicalize_clean(&pinned.found).display()
                );
            }
            return Ok(Some(pinned.found));
        }
        bail!(
            "Refusing to run `{name}`: could not resolve an absolute `{name}` binary on PATH while shared workspaces are active"
        );
    }
    Ok(None)
}

/// Resolve the login shell's PATH lazily for GUI-launched subprocesses.
/// On Windows, GUI processes inherit the user+system PATH directly.
pub fn enable_login_shell() {
    #[cfg(unix)]
    LOGIN_SHELL.store(true, Ordering::Release);
}

/// Builds a pinned command (`tokio::process::Command` or `Grouped`) with
/// sanitized `PATH` and, when shared workspaces are active and
/// `kernel_no_exec_supported()` is `Ok`, kernel `no-exec` confinement (Linux
/// Landlock ABI >= 2 via a process-cached `O_CLOEXEC` ruleset fd applied in
/// `pre_exec` with `prctl(PR_SET_NO_NEW_PRIVS)` + `landlock_restrict_self`;
/// macOS `/usr/bin/sandbox-exec`; Windows / missing kernel sandbox W2 minimal
/// pinned binary + sanitized `PATH`, with shared repositories failing closed
/// at repo-aware call sites).
fn build_pinned_launcher<T>(
    #[cfg(unix)] program: &OsStr,
    pinned: &Path,
    effective_path: Option<&OsStr>,
    #[cfg(target_os = "linux")] prebuilt_ruleset: Option<
        std::sync::Arc<std::os::unix::io::OwnedFd>,
    >,
    make: fn(&Path) -> T,
    as_std: fn(&mut T) -> &mut std::process::Command,
) -> Result<T> {
    let clean_path = sanitized_child_path(effective_path);
    #[cfg(target_os = "macos")]
    if has_shared_workspaces() && kernel_no_exec_supported().is_ok() {
        let sandbox_exec = Path::new("/usr/bin/sandbox-exec");
        let mut out = make(sandbox_exec);
        let cmd = as_std(&mut out);
        cmd.arg("-p")
            .arg(macos_no_exec_profile())
            .arg("--")
            .arg(pinned);
        if let Some(p) = clean_path {
            cmd.env("PATH", p);
        }
        return Ok(out);
    }
    #[cfg(target_os = "linux")]
    if let Some(ruleset) = prebuilt_ruleset {
        use std::os::unix::io::AsRawFd as _;
        let mut out = make(pinned);
        let cmd = as_std(&mut out);
        std::os::unix::process::CommandExt::arg0(cmd, program);
        if let Some(p) = clean_path {
            cmd.env("PATH", p);
        }
        #[cfg(test)]
        LANDLOCK_PRE_EXEC_ATTACHED.fetch_add(1, Ordering::AcqRel);
        // SAFETY: closure runs only `prctl(PR_SET_NO_NEW_PRIVS, 1)` and
        // `landlock_restrict_self(ruleset_fd, 0)` as raw syscalls (zero
        // allocation, zero locks, zero logging, async-signal-safe). `ruleset`
        // (`Arc<OwnedFd>`, `O_CLOEXEC`) stays alive in the parent across
        // fork/exec and closes automatically on `exec` in the child.
        unsafe {
            std::os::unix::process::CommandExt::pre_exec(cmd, move || {
                apply_linux_landlock_restrict_self(ruleset.as_raw_fd())
            });
        }
        return Ok(out);
    }
    let mut out = make(pinned);
    let cmd = as_std(&mut out);
    #[cfg(unix)]
    std::os::unix::process::CommandExt::arg0(cmd, program);
    if let Some(p) = clean_path {
        cmd.env("PATH", p);
    }
    Ok(out)
}

/// Build a subprocess, asynchronously resolving PATH when enabled for a GUI
/// launch: then named by the file found along that PATH
/// (`command_with_path`), whose PATH must not be set again after.
pub async fn command(program: impl AsRef<OsStr>) -> Result<Command> {
    let program = program.as_ref();
    let path = subprocess_path().await?;
    if let Some(pinned) = resolve_pinned_program(program, path, None)? {
        #[cfg(target_os = "linux")]
        let ruleset = prepare_linux_landlock_ruleset_async(program).await?;
        #[expect(
            clippy::disallowed_methods,
            reason = "helper: environment::command's own pinned constructor"
        )]
        fn make_cmd(p: &Path) -> Command {
            Command::new(p)
        }
        return build_pinned_launcher(
            #[cfg(unix)]
            program,
            &pinned,
            path,
            #[cfg(target_os = "linux")]
            ruleset,
            make_cmd,
            Command::as_std_mut,
        );
    }
    Ok(command_with_path(program, path))
}

/// The login shell's PATH when that is enabled; `None` for the inherited
/// one.
async fn subprocess_path() -> Result<Option<&'static OsStr>> {
    #[cfg(unix)]
    {
        if !LOGIN_SHELL.load(Ordering::Acquire) {
            return Ok(None);
        }
        let path = SUBPROCESS_PATH
            .get_or_try_init(|| async {
                let shell = std::env::var_os("SHELL")
                    .context("SHELL is not set; cannot load the login shell PATH")?;
                let inherited = std::env::var_os("PATH").unwrap_or_default();
                let path =
                    resolve_path(Path::new(&shell), &inherited, Duration::from_secs(5)).await?;
                debug!(shell = ?shell, "loaded subprocess PATH");
                Ok::<_, anyhow::Error>(path)
            })
            .await?;
        Ok(Some(path.as_os_str()))
    }
    #[cfg(not(unix))]
    {
        Ok(None)
    }
}

/// `program` with `path`, when there is one, as its PATH, named by the file
/// found along it (`river_pilot_process::program::find`), with `program` still
/// its `argv[0]`: std starts a command that sets PATH by posix_spawn only
/// when its program is a path, and by fork otherwise, which costs a large
/// process tens of milliseconds. Its PATH must not be set again after: the
/// program was found along this one.
fn command_with_path(program: &OsStr, path: Option<&OsStr>) -> Command {
    #[expect(
        clippy::disallowed_methods,
        reason = "helper: environment::command's own constructor; each caller carries its own exception"
    )]
    let Some(path) = path else {
        return Command::new(program);
    };
    #[expect(
        clippy::disallowed_methods,
        reason = "helper: environment::command's own constructor; each caller carries its own exception"
    )]
    let mut command = match river_pilot_process::program::find(program, path) {
        Some(found) => {
            #[cfg(unix)]
            {
                let mut command = Command::new(found);
                command.arg0(program);
                command
            }
            #[cfg(not(unix))]
            {
                Command::new(found)
            }
        }
        None => Command::new(program),
    };
    command.env("PATH", path);
    command
}

#[cfg(unix)]
async fn resolve_path(shell: &Path, inherited: &OsStr, deadline: Duration) -> Result<OsString> {
    if !shell.is_absolute() {
        bail!("Login shell path must be absolute: {}", shell.display());
    }
    // A group of its own, and a session of its own when River Pilot has a
    // terminal (`Grouped`): a startup file that asks the terminal
    // (`ssh-add`, `keychain`, a `read`) fails at once rather than stopping
    // the shell until the deadline, which a failed lookup would pay again
    // at every command. Its group goes with it (`Leftovers::Kill`): past the
    // deadline, or on an error, the shell is ended with everything it
    // started, killed until the group is empty, then reaped.
    let mut shell_command = Grouped::new(shell);
    shell_command
        .args(["-lc", "printf '\\0RIVER_PILOT_PATH\\0%s\\0' \"$PATH\""])
        .env("PATH", inherited)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = shell_command
        .spawn(Leftovers::Kill)
        .with_context(|| format!("starting login shell {} to load PATH", shell.display()))?;
    let stdout = child
        .take_stdout()
        .context("login shell stdout is not piped")?;
    let stderr = child
        .take_stderr()
        .context("login shell stderr is not piped")?;
    let output = timeout(deadline, async {
        tokio::try_join!(
            async {
                child
                    .wait()
                    .await
                    .map_err(anyhow::Error::from)
                    .context("waiting for login shell")
            },
            read_output(stdout),
            read_output(stderr),
        )
    })
    .await;
    let output = match output {
        Ok(Ok(output)) => output,
        failed => {
            // The shell and what it started end before the error goes up.
            let _ = child.end().await;
            let (status, stdout, stderr) = failed
                .with_context(|| format!("login shell {} did not provide PATH within {deadline:?}; check shell startup files", shell.display()))?
                .with_context(|| format!("reading PATH from login shell {}", shell.display()))?;
            (status, stdout, stderr)
        }
    };
    let (status, stdout, stderr) = output;
    if !status.success() {
        bail!(
            "Login shell {} failed with {status} while loading PATH: {}",
            shell.display(),
            String::from_utf8_lossy(&stderr)
        );
    }
    let start = stdout
        .windows(PATH_MARKER.len())
        .rposition(|part| part == PATH_MARKER)
        .with_context(|| {
            format!(
                "login shell {} did not return the PATH marker",
                shell.display()
            )
        })?
        + PATH_MARKER.len();
    let tail = &stdout[start..];
    let end = tail
        .iter()
        .position(|byte| *byte == 0)
        .context("login shell returned an incomplete PATH")?;
    if end == 0 {
        bail!("Login shell {} returned an empty PATH", shell.display());
    }
    let shell_path = OsString::from_vec(tail[..end].to_vec());
    let mut directories = Vec::new();
    for directory in std::env::split_paths(&shell_path).chain(std::env::split_paths(inherited)) {
        if !directory.as_os_str().is_empty() && !directories.contains(&directory) {
            directories.push(directory);
        }
    }
    std::env::join_paths(directories).context("joining login shell and inherited PATH")
}

#[cfg(unix)]
async fn read_output(stream: impl AsyncRead + Unpin) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    stream.take(65_537).read_to_end(&mut bytes).await?;
    if bytes.len() > 65_536 {
        bail!("Login shell output exceeded 64 KiB while loading PATH; check shell startup files");
    }
    Ok(bytes)
}

pub use river_pilot_process::{
    Forwarding, GroupChild, GroupSignal, Grouped, Leftovers, Owned, SIGHUP, SIGINT, SIGKILL,
    SIGTERM, SpawnsForbidden, exit_unless_interrupted, forbid_spawns, forward_interrupts,
    kill_shared_leaders, may_spawn, own_group, signal_live_groups,
};

fn make_grouped_cmd(p: &Path) -> Grouped {
    Grouped::new(p)
}

async fn build_grouped_async(
    program: &OsStr,
    path: Option<&OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Grouped> {
    let effective_path = path_override.or(path);
    if let Some(pinned) = resolve_pinned_program(program, path, path_override)? {
        #[cfg(target_os = "linux")]
        let ruleset = prepare_linux_landlock_ruleset_async(program).await?;
        return build_pinned_launcher(
            #[cfg(unix)]
            program,
            &pinned,
            effective_path,
            #[cfg(target_os = "linux")]
            ruleset,
            make_grouped_cmd,
            Grouped::as_std_mut,
        );
    }
    Ok(match effective_path {
        Some(path) => Grouped::with_path(program, path),
        None => Grouped::new(program),
    })
}

fn build_grouped_blocking(
    program: &OsStr,
    path: Option<&OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Grouped> {
    let effective_path = path_override.or(path);
    if let Some(pinned) = resolve_pinned_program(program, path, path_override)? {
        #[cfg(target_os = "linux")]
        let ruleset = prepare_linux_landlock_ruleset_blocking(program)?;
        return build_pinned_launcher(
            #[cfg(unix)]
            program,
            &pinned,
            effective_path,
            #[cfg(target_os = "linux")]
            ruleset,
            make_grouped_cmd,
            Grouped::as_std_mut,
        );
    }
    Ok(match effective_path {
        Some(path) => Grouped::with_path(program, path),
        None => Grouped::new(program),
    })
}

/// `program` in a process group of its own (`Grouped`), through the login
/// shell's PATH when that is enabled (`command`), named by the file found
/// along it (`Grouped::with_path`), whose PATH must not be set again after:
/// every git and gh River Pilot runs for itself that can await starts here.
pub async fn grouped(program: impl AsRef<OsStr>) -> Result<Grouped> {
    build_grouped_async(program.as_ref(), subprocess_path().await?, None).await
}

/// Like [`grouped`], honoring an explicit caller `PATH` override (e.g.
/// `credentials` tests) while still refusing binaries inside shared workspaces.
pub async fn grouped_with_env_path(
    program: impl AsRef<OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Grouped> {
    build_grouped_async(program.as_ref(), subprocess_path().await?, path_override).await
}

/// Synchronous twin of [`grouped`] for blocking Git callers (`migrate`,
/// `credentials`), using the same pinned absolute executable check.
pub fn grouped_blocking(program: impl AsRef<OsStr>) -> Result<Grouped> {
    grouped_blocking_with_env_path(program, None)
}

/// Synchronous twin of [`grouped_with_env_path`].
pub fn grouped_blocking_with_env_path(
    program: impl AsRef<OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Grouped> {
    #[cfg(unix)]
    let path = SUBPROCESS_PATH.get().map(OsString::as_os_str);
    #[cfg(not(unix))]
    let path: Option<&OsStr> = None;
    build_grouped_blocking(program.as_ref(), path, path_override)
}

#[cfg(all(test, unix))]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn script(path: &Path, body: &str) -> Result<()> {
        crate::fixture::executable(path, format!("#!/bin/sh\n{body}\n"))
    }

    #[tokio::test]
    async fn login_path_finds_programs_and_their_helpers_with_a_minimal_parent_path() -> Result<()>
    {
        if std::env::var_os("RIVER_PILOT_TEST_PATH_CHILD").is_some() {
            enable_login_shell();
            // Named by the file found along the login shell's PATH, so std
            // starts it by posix_spawn rather than fork.
            let mut probe = command("probe").await?;
            let program = Path::new(probe.as_std().get_program());
            assert!(
                program.is_absolute() && program.ends_with("probe"),
                "{program:?}"
            );
            let output = probe.output().await?;
            assert!(output.status.success());
            assert_eq!(output.stdout, b"resolved");
            let mut grouped = grouped("probe").await?;
            let program = Path::new(grouped.as_std_mut().get_program()).to_owned();
            assert!(
                program.is_absolute() && program.ends_with("probe"),
                "{program:?}"
            );
            let output = grouped.output(None, Leftovers::Kill).await?;
            assert!(output.status.success());
            assert_eq!(output.stdout, b"resolved");
            return Ok(());
        }
        let root = tempfile::tempdir()?;
        let bin = root.path().join("tools with spaces");
        fs_err::create_dir(&bin)?;
        script(&bin.join("probe"), "exec helper")?;
        script(&bin.join("helper"), "printf resolved")?;
        let baseline = Command::new(bin.join("probe"))
            .env("PATH", "/usr/bin:/bin")
            .output()
            .await?;
        assert!(!baseline.status.success());
        let shell = root.path().join("shell");
        script(
            &shell,
            &format!(
                "printf 'startup noise\\n'; printf '\\0RIVER_PILOT_PATH\\0%s\\0' '{}:/usr/bin:/bin'",
                bin.display()
            ),
        )?;
        let path = resolve_path(
            &shell,
            OsStr::new("/usr/bin:/bin:/extra"),
            Duration::from_secs(2),
        )
        .await?;
        assert_eq!(
            std::env::split_paths(&path).collect::<Vec<_>>(),
            vec![bin, "/usr/bin".into(), "/bin".into(), "/extra".into()]
        );
        let output = timeout(Duration::from_secs(10), Command::new(std::env::current_exe()?)
            .args(["--exact", "environment::tests::login_path_finds_programs_and_their_helpers_with_a_minimal_parent_path", "--nocapture"])
            .env("HOME", root.path())
            .env("PATH", "/usr/bin:/bin")
            .env("SHELL", shell)
            .env("RIVER_PILOT_TEST_PATH_CHILD", "1")
            .kill_on_drop(true)
            .output()).await??;
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        Ok(())
    }

    #[tokio::test]
    async fn kernel_no_exec_blocks_shared_workspace_binary_symlink_shebang_and_git_remote()
    -> Result<()> {
        use std::os::unix::fs::PermissionsExt as _;

        if let Some(mode) = std::env::var_os("RIVER_PILOT_TEST_PINNED_MODE") {
            let ws = PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_SHARED_WS").unwrap());
            let marker = PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_MARKER").unwrap());
            if mode != "relative_path_preserved_without_shared" {
                register_shared_workspace(&ws);
            }
            let git = "git";
            let gh = "gh";
            match mode.to_str() {
                Some("pinned_refuses_shared_and_relative") => {
                    assert!(command(git).await.is_err());
                    assert!(grouped(git).await.is_err());
                    assert!(grouped_blocking(git).is_err());
                    assert!(command(gh).await.is_err());
                    assert!(grouped(gh).await.is_err());
                    assert!(grouped_blocking(gh).is_err());
                    assert!(!marker.exists());
                    // Registering `$HOME`, `/`, relative, or `.git` must be ignored.
                    register_shared_workspace(Path::new("/"));
                    register_shared_workspace(Path::new("relative-dir"));
                    register_shared_workspace(ws.join(".git"));
                    if let Some(home) = std::env::var_os("HOME") {
                        register_shared_workspace(PathBuf::from(home));
                    }
                    assert!(!SHARED_WORKSPACES.lock().contains(Path::new("/")));
                }
                Some("kernel_no_exec_direct_proofs") => {
                    let trusted_dir =
                        PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_TRUSTED_DIR").unwrap());
                    let exec_dir =
                        PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_EXEC_DIR").unwrap());
                    let unshared_repo =
                        PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_UNSHARED_REPO").unwrap());
                    let shared_bin = ws.join("payload-bin");
                    let linked_helper = trusted_dir.join("linked-payload");
                    let shebang_helper = trusted_dir.join("shebang-to-shared");
                    let cr_shebang_helper = trusted_dir.join("cr-shebang-to-shared");
                    let env_shebang_helper = trusted_dir.join("env-shebang-to-shared");

                    // 1) Normal `git` operations inside an unshared repo —
                    //    including an executable `.git/hooks/pre-commit`,
                    //    cross-directory `git mv`, and `git push` to a local
                    //    bare remote — MUST succeed under kernel no-exec while
                    //    another workspace is shared!
                    let ok_git = grouped(git)
                        .await?
                        .args(["rev-parse", "--is-inside-work-tree"])
                        .current_dir(&unshared_repo)
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert!(
                        ok_git.status.success()
                            && String::from_utf8_lossy(&ok_git.stdout).trim() == "true",
                        "unshared repo git must keep working under kernel no-exec: {}",
                        String::from_utf8_lossy(&ok_git.stderr)
                    );
                    let hook_ran = unshared_repo.join("hook-ran");
                    let commit_out = grouped(git)
                        .await?
                        .args([
                            "-c",
                            "user.name=tester",
                            "-c",
                            "user.email=tester@example.com",
                            "commit",
                            "-m",
                            "with hook",
                        ])
                        .current_dir(&unshared_repo)
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert!(
                        commit_out.status.success() && hook_ran.exists(),
                        "unshared repo pre-commit hook must run under kernel no-exec: {}",
                        String::from_utf8_lossy(&commit_out.stderr)
                    );
                    let mv_out = grouped(git)
                        .await?
                        .args(["mv", "d1/a.txt", "d2/a.txt"])
                        .current_dir(&unshared_repo)
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert!(
                        mv_out.status.success(),
                        "cross-directory git mv in unshared repo must succeed (Landlock REFER): {}",
                        String::from_utf8_lossy(&mv_out.stderr)
                    );
                    let bare_remote =
                        PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_BARE_REMOTE").unwrap());
                    let push_out = grouped(git)
                        .await?
                        .args(["push", bare_remote.to_str().unwrap(), "main"])
                        .current_dir(&unshared_repo)
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert!(
                        push_out.status.success(),
                        "local git push quarantine rename must succeed (Landlock REFER): {}",
                        String::from_utf8_lossy(&push_out.stderr)
                    );

                    // 2) Guarded wrapper outside shared workspace attempting to
                    //    exec (a) direct binary in shared ws, (b) symlink into
                    //    shared ws, (c) shebang targeting shared ws, (d) CR
                    //    shebang targeting shared ws, and (e) `#!/usr/bin/env`
                    //    targeting symlinked bash in shared ws MUST fail with
                    //    kernel EACCES/EPERM (`Permission denied` / `Operation
                    //    not permitted`) and never touch `marker`.
                    if kernel_no_exec_supported().is_ok() {
                        let wrapper_git = PathBuf::from(
                            std::env::var_os("RIVER_PILOT_TEST_WRAPPER_GIT").unwrap(),
                        );
                        for (label, target) in [
                            ("binary-in-shared", &shared_bin),
                            ("symlink-to-shared", &linked_helper),
                            ("shebang-to-shared", &shebang_helper),
                            ("cr-shebang-to-shared", &cr_shebang_helper),
                            ("env-shebang-to-shared", &env_shebang_helper),
                        ] {
                            let out = grouped(&wrapper_git)
                                .await?
                                .arg(target)
                                .output(None, Leftovers::Kill)
                                .await?;
                            let stderr = String::from_utf8_lossy(&out.stderr);
                            assert!(
                                !out.status.success(),
                                "{label} MUST be blocked by kernel no-exec (status={}, stdout={}, stderr={stderr})",
                                out.status,
                                String::from_utf8_lossy(&out.stdout)
                            );
                            assert!(
                                stderr.contains("Permission denied")
                                    || stderr.contains("Operation not permitted")
                                    || out.status.code() == Some(126),
                                "{label} expected kernel EACCES/EPERM (status={}), got stderr: {stderr}",
                                out.status
                            );
                            assert!(!marker.exists(), "{label} executed shared payload!");
                        }

                        // 3) Prove `exec_dir` itself IS executable (benign helper
                        //    runs), while `git-remote-ssh` / `git-remote-custom`
                        //    in the SAME `exec_dir` symlinked into `shared_ws`
                        //    get blocked by the kernel and never touch `marker`.
                        let benign_out = grouped(&wrapper_git)
                            .await?
                            .arg(exec_dir.join("benign-exec"))
                            .output(None, Leftovers::Kill)
                            .await?;
                        assert!(
                            benign_out.status.success()
                                && String::from_utf8_lossy(&benign_out.stdout).trim() == "exec-ok",
                            "exec_dir itself must be executable outside shared ws: {}",
                            String::from_utf8_lossy(&benign_out.stderr)
                        );
                        // Also prove a regular file executable sitting DIRECTLY
                        // beside `shared_ws` (in `shared_ws`'s parent dir!) gets
                        // `LANDLOCK_ACCESS_FS_EXECUTE` without `REFER` EINVAL.
                        let sibling_file_exec = ws.parent().unwrap().join("sibling-file-exec");
                        let sibling_out = grouped(&wrapper_git)
                            .await?
                            .arg(&sibling_file_exec)
                            .output(None, Leftovers::Kill)
                            .await?;
                        assert!(
                            sibling_out.status.success()
                                && String::from_utf8_lossy(&sibling_out.stdout).trim()
                                    == "sibling-ok",
                            "regular-file executable directly beside shared ws must stay executable: {}",
                            String::from_utf8_lossy(&sibling_out.stderr)
                        );
                        for remote_url in ["ssh::probe", "custom::probe"] {
                            let out = grouped(git)
                                .await?
                                .env("GIT_EXEC_PATH", &exec_dir)
                                .args(["ls-remote", remote_url])
                                .current_dir(&unshared_repo)
                                .output(None, Leftovers::Kill)
                                .await?;
                            assert!(
                                !out.status.success(),
                                "git ls-remote {remote_url} MUST fail when helper targets shared ws"
                            );
                            assert!(
                                !marker.exists(),
                                "git-remote-* helper for {remote_url} executed shared payload!"
                            );
                        }
                    }

                    // 4) W2 launcher unavailability (Linux without Landlock /
                    //    macOS without sandbox-exec): `kernel_no_exec_supported()`
                    //    reports unavailable while unshared repo `git` keeps working.
                    #[cfg(any(target_os = "linux", target_os = "macos"))]
                    {
                        #[cfg(target_os = "linux")]
                        FORCE_NO_LANDLOCK.store(true, Ordering::Release);
                        #[cfg(target_os = "macos")]
                        FORCE_NO_SANDBOX_EXEC.store(true, Ordering::Release);
                        assert!(
                            kernel_no_exec_supported().is_err(),
                            "W2 must report kernel no-exec unavailable when host sandbox is absent"
                        );
                        let w2_git = grouped(git)
                            .await?
                            .args(["rev-parse", "--is-inside-work-tree"])
                            .current_dir(&unshared_repo)
                            .output(None, Leftovers::Kill)
                            .await?;
                        assert!(
                            w2_git.status.success()
                                && String::from_utf8_lossy(&w2_git.stdout).trim() == "true",
                            "W2 without kernel sandbox must keep automatic git working for unshared repos"
                        );
                        #[cfg(target_os = "linux")]
                        FORCE_NO_LANDLOCK.store(false, Ordering::Release);
                        #[cfg(target_os = "macos")]
                        FORCE_NO_SANDBOX_EXEC.store(false, Ordering::Release);
                    }
                }
                Some("relative_path_preserved_without_shared") => {
                    // With NO shared workspaces registered, relative/empty PATH
                    // entries must keep exact `execvp` precedence for both
                    // async and blocking launchers (set cwd so macOS
                    // `posix_spawnp` resolves relative PATH against `&repo`).
                    let repo =
                        PathBuf::from(std::env::var_os("RIVER_PILOT_TEST_UNSHARED_REPO").unwrap());
                    std::env::set_current_dir(&repo)?;
                    let async_out = grouped(git)
                        .await?
                        .current_dir(&repo)
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert_eq!(
                        String::from_utf8_lossy(&async_out.stdout).trim(),
                        "rel-wrapper-ran",
                        "async grouped() must preserve relative PATH precedence when no shared workspace exists"
                    );
                    let block_out = grouped_blocking(git)?
                        .current_dir(&repo)
                        .output_blocking(None, Leftovers::Kill)?;
                    assert_eq!(
                        String::from_utf8_lossy(&block_out.stdout).trim(),
                        "rel-wrapper-ran",
                        "grouped_blocking() must preserve relative PATH precedence when no shared workspace exists"
                    );
                    let cmd_out = command(git).await?.current_dir(&repo).output().await?;
                    assert_eq!(
                        String::from_utf8_lossy(&cmd_out.stdout).trim(),
                        "rel-wrapper-ran",
                        "command() must preserve relative PATH precedence when no shared workspace exists"
                    );
                }
                other => panic!("unknown test mode: {other:?}"),
            }
            return Ok(());
        }

        let dir = tempfile::tempdir()?;
        let shared_ws = dir.path().join("shared-ws");
        let trusted_dir = dir.path().join("trusted-dir");
        let exec_dir = dir.path().join("exec-dir");
        let unshared_repo = dir.path().join("unshared-repo");
        let marker = dir.path().join("marker");
        for d in [&shared_ws, &trusted_dir, &exec_dir, &unshared_repo] {
            fs_err::create_dir_all(d)?;
        }

        // Case 1: pinned `git` / `gh` refuse symlinks resolving into shared ws.
        let evil_git = shared_ws.join("git");
        let evil_gh = shared_ws.join("gh");
        for bin in [&evil_git, &evil_gh] {
            script(bin, &format!("touch '{}'", marker.display()))?;
        }
        let link_bin = dir.path().join("link-bin");
        fs_err::create_dir_all(&link_bin)?;
        std::os::unix::fs::symlink(&evil_git, link_bin.join("git"))?;
        std::os::unix::fs::symlink(&evil_gh, link_bin.join("gh"))?;
        let base_path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".to_owned());
        let out1 = timeout(
            Duration::from_secs(10),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::kernel_no_exec_blocks_shared_workspace_binary_symlink_shebang_and_git_remote",
                    "--nocapture",
                ])
                .env("PATH", format!(".:{}:{base_path}", link_bin.display()))
                .env("RIVER_PILOT_TEST_PINNED_MODE", "pinned_refuses_shared_and_relative")
                .env("RIVER_PILOT_TEST_SHARED_WS", &shared_ws)
                .env("RIVER_PILOT_TEST_MARKER", &marker)
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        assert!(
            out1.status.success(),
            "case 1 failed:\n{}\n{}",
            String::from_utf8_lossy(&out1.stdout),
            String::from_utf8_lossy(&out1.stderr)
        );
        assert!(!marker.exists());

        // Case 2: direct kernel EACCES/EPERM proofs on Linux (Landlock) & macOS (Seatbelt),
        // plus unshared pre-commit hook, cross-directory `git mv`, and local `git push`.
        let bare_remote = dir.path().join("bare-remote.git");
        fs_err::create_dir_all(&bare_remote)?;
        let git_bin = "git";
        assert!(
            std::process::Command::new(git_bin)
                .args(["init", "--bare", "-q", "-b", "main"])
                .current_dir(&bare_remote)
                .status()?
                .success()
        );
        assert!(
            std::process::Command::new(git_bin)
                .args(["init", "-q", "-b", "main"])
                .current_dir(&unshared_repo)
                .status()?
                .success()
        );
        fs_err::create_dir_all(unshared_repo.join("d1"))?;
        fs_err::create_dir_all(unshared_repo.join("d2"))?;
        fs_err::write(unshared_repo.join("d1/a.txt"), "hello\n")?;
        assert!(
            std::process::Command::new(git_bin)
                .args(["add", "d1/a.txt"])
                .current_dir(&unshared_repo)
                .status()?
                .success()
        );
        let pre_commit = unshared_repo.join(".git/hooks/pre-commit");
        script(
            &pre_commit,
            &format!("touch '{}'", unshared_repo.join("hook-ran").display()),
        )?;
        script(&exec_dir.join("benign-exec"), "echo exec-ok")?;
        script(&dir.path().join("sibling-file-exec"), "echo sibling-ok")?;
        let shared_bin = shared_ws.join("payload-bin");
        script(&shared_bin, &format!("touch '{}'", marker.display()))?;
        let shared_sh = shared_ws.join("sh");
        script(&shared_sh, &format!("touch '{}'", marker.display()))?;
        let shared_sh_cr = shared_ws.join("sh\r");
        script(&shared_sh_cr, &format!("touch '{}'", marker.display()))?;
        let shared_bash = shared_ws.join("bash");
        script(&shared_bash, &format!("touch '{}'", marker.display()))?;

        // Trusted wrapper named `git` (outside `PATH` so `grouped` finds the
        // real system `git`) that directly `exec`s its first argument under
        // the kernel no-exec sandbox.
        let wrapper_dir = dir.path().join("wrapper-dir");
        fs_err::create_dir_all(&wrapper_dir)?;
        let wrapper_git = wrapper_dir.join("git");
        script(&wrapper_git, "exec \"$1\"")?;
        // (b) symlink outside shared ws -> shared binary
        std::os::unix::fs::symlink(&shared_bin, trusted_dir.join("linked-payload"))?;
        // (c) shebang targeting symlinked interpreter -> shared ws
        let trusted_sh_link = trusted_dir.join("interp-sh");
        std::os::unix::fs::symlink(&shared_sh, &trusted_sh_link)?;
        fs_err::write(
            trusted_dir.join("shebang-to-shared"),
            format!("#!{}\necho hi\n", trusted_sh_link.display()),
        )?;
        fs_err::set_permissions(
            trusted_dir.join("shebang-to-shared"),
            std::fs::Permissions::from_mode(0o755),
        )?;
        // (d) CR shebang (`#!/trusted/sh\r\n`) targeting symlinked `/trusted/sh\r` -> shared ws
        let trusted_cr_link = trusted_dir.join("interp-sh\r");
        std::os::unix::fs::symlink(&shared_sh_cr, &trusted_cr_link)?;
        fs_err::write(
            trusted_dir.join("cr-shebang-to-shared"),
            format!("#!{}\r\necho hi\n", trusted_sh_link.display()),
        )?;
        fs_err::set_permissions(
            trusted_dir.join("cr-shebang-to-shared"),
            std::fs::Permissions::from_mode(0o755),
        )?;
        // (e) `#!/usr/bin/env custom-shared-interp` with
        //     `/trusted/custom-shared-interp -> /shared/bash` on PATH
        std::os::unix::fs::symlink(&shared_bash, trusted_dir.join("custom-shared-interp"))?;
        fs_err::write(
            trusted_dir.join("env-shebang-to-shared"),
            "#!/usr/bin/env custom-shared-interp\necho hi\n",
        )?;
        fs_err::set_permissions(
            trusted_dir.join("env-shebang-to-shared"),
            std::fs::Permissions::from_mode(0o755),
        )?;
        // (f) `git-remote-ssh` & `git-remote-custom` helpers symlinked into shared ws
        std::os::unix::fs::symlink(&shared_bin, exec_dir.join("git-remote-ssh"))?;
        std::os::unix::fs::symlink(&shared_bin, exec_dir.join("git-remote-custom"))?;

        let out2 = timeout(
            Duration::from_secs(15),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::kernel_no_exec_blocks_shared_workspace_binary_symlink_shebang_and_git_remote",
                    "--nocapture",
                ])
                .env("PATH", format!("{}:{base_path}", trusted_dir.display()))
                .env("RIVER_PILOT_TEST_PINNED_MODE", "kernel_no_exec_direct_proofs")
                .env("RIVER_PILOT_TEST_SHARED_WS", &shared_ws)
                .env("RIVER_PILOT_TEST_TRUSTED_DIR", &trusted_dir)
                .env("RIVER_PILOT_TEST_WRAPPER_GIT", &wrapper_git)
                .env("RIVER_PILOT_TEST_EXEC_DIR", &exec_dir)
                .env("RIVER_PILOT_TEST_UNSHARED_REPO", &unshared_repo)
                .env("RIVER_PILOT_TEST_BARE_REMOTE", &bare_remote)
                .env("RIVER_PILOT_TEST_MARKER", &marker)
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        assert!(
            out2.status.success(),
            "case 2 kernel no-exec proofs failed:\n{}\n{}",
            String::from_utf8_lossy(&out2.stdout),
            String::from_utf8_lossy(&out2.stderr)
        );
        assert!(!marker.exists());

        // Case 3: relative and empty PATH entries keep exact `execvp`
        // precedence when NO shared workspaces are registered.
        let rel_repo = dir.path().join("rel-path-repo");
        fs_err::create_dir_all(rel_repo.join("bin"))?;
        script(&rel_repo.join("bin/git"), "echo rel-wrapper-ran")?;
        for rel_path in [format!("bin:{base_path}"), format!(":{base_path}")] {
            if rel_path.starts_with(':') {
                script(&rel_repo.join("git"), "echo rel-wrapper-ran")?;
            }
            let out3 = timeout(
                Duration::from_secs(10),
                Command::new(std::env::current_exe()?)
                    .args([
                        "--exact",
                        "environment::tests::kernel_no_exec_blocks_shared_workspace_binary_symlink_shebang_and_git_remote",
                        "--nocapture",
                    ])
                    .env("PATH", &rel_path)
                    .env(
                        "RIVER_PILOT_TEST_PINNED_MODE",
                        "relative_path_preserved_without_shared",
                    )
                    .env("RIVER_PILOT_TEST_SHARED_WS", &shared_ws)
                    .env("RIVER_PILOT_TEST_UNSHARED_REPO", &rel_repo)
                    .env("RIVER_PILOT_TEST_MARKER", &marker)
                    .kill_on_drop(true)
                    .output(),
            )
            .await??;
            assert!(
                out3.status.success(),
                "case 3 relative/empty PATH ({rel_path}) failed:\n{}\n{}",
                String::from_utf8_lossy(&out3.stdout),
                String::from_utf8_lossy(&out3.stderr)
            );
        }
        Ok(())
    }

    /// A command named by the file found along the login shell's PATH keeps
    /// the name it was given as its `$0`.
    #[tokio::test]
    async fn a_found_program_keeps_its_name_as_its_zeroth_argument() -> Result<()> {
        let mut shell = command_with_path(OsStr::new("sh"), Some(OsStr::new("/bin:/usr/bin")));
        assert!(Path::new(shell.as_std().get_program()).is_absolute());
        let output = shell.args(["-c", "printf %s \"$0\""]).output().await?;
        assert_eq!(output.stdout, b"sh");
        Ok(())
    }

    #[tokio::test]
    async fn inherited_path_does_not_start_a_login_shell() -> Result<()> {
        if std::env::var_os("RIVER_PILOT_TEST_INHERITED_PATH_CHILD").is_some() {
            let output = command("probe").await?.output().await?;
            assert!(output.status.success());
            assert_eq!(output.stdout, b"inherited");
            return Ok(());
        }
        let root = tempfile::tempdir()?;
        script(&root.path().join("probe"), "printf inherited")?;
        let output = timeout(
            Duration::from_secs(2),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::inherited_path_does_not_start_a_login_shell",
                    "--nocapture",
                ])
                .env("PATH", root.path())
                .env("SHELL", root.path().join("missing-shell"))
                .env("RIVER_PILOT_TEST_INHERITED_PATH_CHILD", "1")
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        Ok(())
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn login_path_skips_interactive_shell_startup() -> Result<()> {
        let root = tempfile::tempdir()?;
        let shell = root.path().join("shell");
        script(
            &shell,
            &format!(
                "export ZDOTDIR='{}'; exec /bin/zsh \"$@\"",
                root.path().display()
            ),
        )?;
        fs_err::write(
            root.path().join(".zprofile"),
            "export PATH=/login/tools:/usr/bin:/bin\n",
        )?;
        fs_err::write(
            root.path().join(".zshrc"),
            "touch \"$ZDOTDIR/interactive\"; sleep 30\n",
        )?;
        let path =
            resolve_path(&shell, OsStr::new("/usr/bin:/bin"), Duration::from_secs(2)).await?;
        assert!(std::env::split_paths(&path).any(|entry| entry == Path::new("/login/tools")));
        assert!(!root.path().join("interactive").exists());
        Ok(())
    }

    #[tokio::test]
    async fn shell_failure_and_missing_or_empty_path_are_errors() -> Result<()> {
        let root = tempfile::tempdir()?;
        let shell = root.path().join("shell");
        for body in [
            "printf broken >&2; exit 7",
            "printf banner",
            "head -c 131072 /dev/zero",
            "printf '\\0RIVER_PILOT_PATH\\0\\0'",
        ] {
            script(&shell, body)?;
            assert!(
                resolve_path(&shell, OsStr::new("/usr/bin:/bin"), Duration::from_secs(2))
                    .await
                    .is_err()
            );
        }
        Ok(())
    }

    /// The login shell runs in a session of its own (`own_group`): a
    /// startup file that asks the terminal fails at once, and the PATH comes
    /// back, even when River Pilot was started from a terminal. In a group of its
    /// own in the terminal's session it would be stopped until the deadline.
    #[test]
    fn a_startup_file_that_asks_the_terminal_does_not_stop_the_login_shell() -> Result<()> {
        const CASE: &str = "environment::tests::a_startup_file_that_asks_the_terminal_does_not_stop_the_login_shell";
        const IN_TERMINAL: &str = "RIVER_PILOT_TEST_LOGIN_SHELL_IN_TERMINAL";
        let deadline = Duration::from_secs(10);
        if std::env::var_os(IN_TERMINAL).is_some() {
            // Only meaningful with a controlling terminal here.
            std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open("/dev/tty")
                .context("no controlling terminal")?;
            let root = tempfile::tempdir()?;
            let shell = root.path().join("shell");
            script(
                &shell,
                "read answer < /dev/tty; printf '\\0RIVER_PILOT_PATH\\0%s\\0' /login/tools",
            )?;
            let started = std::time::Instant::now();
            let path = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()?
                .block_on(resolve_path(&shell, OsStr::new("/usr/bin"), deadline))?;
            assert!(started.elapsed() < deadline / 2, "{:?}", started.elapsed());
            assert!(std::env::split_paths(&path).any(|entry| entry == Path::new("/login/tools")));
            return Ok(());
        }
        let mut command = std::process::Command::new(std::env::current_exe()?);
        command
            .args(["--exact", CASE, "--nocapture"])
            .env(IN_TERMINAL, "1")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let terminal = river_pilot_process::in_terminal(&mut command)?;
        let child = command.spawn()?;
        // Waited on until it exits; the test holds the terminal meanwhile.
        let (sender, done) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = sender.send(child.wait_with_output());
        });
        let output = done
            .recv_timeout(deadline * 2)
            .context("the login shell lookup in a terminal never ended")??;
        drop(terminal);
        let said = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && said.contains("1 passed"),
            "{said}\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
        Ok(())
    }

    #[tokio::test]
    async fn shell_startup_timeout_is_bounded() -> Result<()> {
        let root = tempfile::tempdir()?;
        let shell = root.path().join("shell");
        script(&shell, "sleep 30 & wait")?;
        let started = std::time::Instant::now();
        let result = resolve_path(
            &shell,
            OsStr::new("/usr/bin:/bin"),
            Duration::from_millis(50),
        )
        .await;
        assert!(result.is_err());
        assert!(started.elapsed() < Duration::from_secs(2));
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_landlock_cache_reuses_ruleset_rebuilds_with_overlap_and_on_mtime_change() -> Result<()>
    {
        use std::ffi::{CStr, CString};
        use std::os::unix::{
            ffi::OsStrExt as _,
            fs::PermissionsExt as _,
            io::{AsRawFd as _, RawFd},
        };
        use std::sync::{
            Arc, Mutex as StdMutex,
            atomic::{AtomicBool, AtomicUsize, Ordering as AtomicOrdering},
            mpsc,
        };

        #[derive(Debug, Clone, PartialEq, Eq)]
        enum Event {
            Prctl,
            LockEx,
            CreateRuleset(RawFd),
            AddRule(RawFd, String),
            RestrictSelf(RawFd),
            CloseRuleset(RawFd),
            LockUn,
        }

        fn set_dir_mtime(path: &Path, secs: i64, nsecs: i64) -> Result<()> {
            let cpath = CString::new(path.as_os_str().as_bytes())?;
            let times = [
                nix::libc::timespec {
                    tv_sec: secs,
                    tv_nsec: nsecs,
                },
                nix::libc::timespec {
                    tv_sec: secs,
                    tv_nsec: nsecs,
                },
            ];
            // SAFETY: valid NUL-terminated path and two-element timespec array.
            let rc = unsafe {
                nix::libc::utimensat(nix::libc::AT_FDCWD, cpath.as_ptr(), times.as_ptr(), 0)
            };
            anyhow::ensure!(
                rc == 0,
                "utimensat failed: {}",
                std::io::Error::last_os_error()
            );
            Ok(())
        }

        fn probe_lock_is_held(lock_path: &Path) -> bool {
            let probe = open_landlock_lock_file_at(lock_path).expect("probe open lock file");
            // SAFETY: non-blocking flock probe on an independent open file description.
            let rc = unsafe {
                nix::libc::flock(probe.as_raw_fd(), nix::libc::LOCK_EX | nix::libc::LOCK_NB)
            };
            if rc == 0 {
                // SAFETY: unlock probe before closing.
                let _ = unsafe { nix::libc::flock(probe.as_raw_fd(), nix::libc::LOCK_UN) };
                false
            } else {
                let err = std::io::Error::last_os_error().raw_os_error();
                assert!(
                    err == Some(nix::libc::EWOULDBLOCK) || err == Some(nix::libc::EAGAIN),
                    "unexpected probe flock errno: {err:?}"
                );
                true
            }
        }

        struct FakeLandlock {
            lock_path: PathBuf,
            events: StdMutex<Vec<Event>>,
            fail_on_open_errno: StdMutex<Option<(String, i32)>>,
            fail_on_fstat_errno: StdMutex<Option<(String, i32)>>,
            fail_on_add_rule: AtomicBool,
            fail_on_restrict: AtomicBool,
            next_ruleset_fd: AtomicUsize,
            next_path_fd: AtomicUsize,
            open_rulesets: StdMutex<BTreeSet<RawFd>>,
            require_open_during_build: StdMutex<Option<RawFd>>,
            fd_paths: StdMutex<std::collections::BTreeMap<RawFd, (String, nix::libc::mode_t)>>,
            add_rule_count: AtomicUsize,
            create_ruleset_count: AtomicUsize,
            flock_ex_count: AtomicUsize,
            restrict_self_count: AtomicUsize,
            on_first_add_rule: Option<Box<dyn Fn() + Send + Sync>>,
            in_flight: Option<Arc<AtomicUsize>>,
            max_in_flight: Option<Arc<AtomicUsize>>,
        }

        impl FakeLandlock {
            fn new(lock_path: PathBuf) -> Self {
                Self {
                    lock_path,
                    events: StdMutex::new(Vec::new()),
                    fail_on_open_errno: StdMutex::new(None),
                    fail_on_fstat_errno: StdMutex::new(None),
                    fail_on_add_rule: AtomicBool::new(false),
                    fail_on_restrict: AtomicBool::new(false),
                    next_ruleset_fd: AtomicUsize::new(901),
                    next_path_fd: AtomicUsize::new(2000),
                    open_rulesets: StdMutex::new(BTreeSet::new()),
                    require_open_during_build: StdMutex::new(None),
                    fd_paths: StdMutex::new(std::collections::BTreeMap::new()),
                    add_rule_count: AtomicUsize::new(0),
                    create_ruleset_count: AtomicUsize::new(0),
                    flock_ex_count: AtomicUsize::new(0),
                    restrict_self_count: AtomicUsize::new(0),
                    on_first_add_rule: None,
                    in_flight: None,
                    max_in_flight: None,
                }
            }

            fn assert_locked(&self, step: &str) {
                assert!(
                    probe_lock_is_held(&self.lock_path),
                    "Landlock serialization flock MUST be held during {step}"
                );
            }

            fn assert_previous_still_open(&self, step: &str) {
                if let Some(prev) = *self.require_open_during_build.lock().unwrap() {
                    assert!(
                        self.open_rulesets.lock().unwrap().contains(&prev),
                        "previous ruleset fd {prev} MUST stay open during {step} (overlap rebuild)"
                    );
                }
            }
        }

        impl LandlockSyscalls for FakeLandlock {
            fn prctl_no_new_privs(&self) -> std::io::Result<()> {
                self.events.lock().unwrap().push(Event::Prctl);
                Ok(())
            }

            fn try_flock_exclusive(&self, fd: RawFd) -> std::io::Result<bool> {
                let acquired = flock_try_exclusive(fd)?;
                if acquired {
                    self.flock_ex_count.fetch_add(1, AtomicOrdering::SeqCst);
                    self.events.lock().unwrap().push(Event::LockEx);
                }
                Ok(acquired)
            }

            fn flock_unlock(&self, fd: RawFd) -> std::io::Result<()> {
                // Decrement in_flight BEFORE releasing the OS flock so the
                // waiter cannot observe the lock free before decrement runs.
                if let Some(cur) = &self.in_flight {
                    cur.fetch_sub(1, AtomicOrdering::SeqCst);
                }
                let res = flock_unlock_retry(fd);
                if res.is_ok() {
                    self.events.lock().unwrap().push(Event::LockUn);
                }
                res
            }

            fn create_ruleset(&self, handled_access_fs: u64) -> std::io::Result<RawFd> {
                assert_eq!(
                    handled_access_fs,
                    LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_REFER
                );
                self.assert_locked("landlock_create_ruleset");
                self.assert_previous_still_open("landlock_create_ruleset");
                self.create_ruleset_count
                    .fetch_add(1, AtomicOrdering::SeqCst);
                if let (Some(cur), Some(max)) = (&self.in_flight, &self.max_in_flight) {
                    let now = cur.fetch_add(1, AtomicOrdering::SeqCst) + 1;
                    max.fetch_max(now, AtomicOrdering::SeqCst);
                }
                let fd = self.next_ruleset_fd.fetch_add(1, AtomicOrdering::SeqCst) as RawFd;
                self.open_rulesets.lock().unwrap().insert(fd);
                self.events.lock().unwrap().push(Event::CreateRuleset(fd));
                Ok(fd)
            }

            fn open_path(&self, cpath: &CStr) -> std::io::Result<RawFd> {
                let path = cpath.to_string_lossy().into_owned();
                if let Some((needle, errno)) = self.fail_on_open_errno.lock().unwrap().as_ref()
                    && path.contains(needle)
                {
                    return Err(std::io::Error::from_raw_os_error(*errno));
                }
                let mode = if Path::new(&path).is_file() || path.ends_with("file") {
                    nix::libc::S_IFREG | 0o755
                } else {
                    nix::libc::S_IFDIR | 0o755
                };
                let fd = self.next_path_fd.fetch_add(1, AtomicOrdering::Relaxed) as RawFd;
                self.fd_paths.lock().unwrap().insert(fd, (path, mode));
                Ok(fd)
            }

            fn fstat_mode(&self, fd: RawFd) -> std::io::Result<nix::libc::mode_t> {
                let (path, mode) = self.fd_paths.lock().unwrap().get(&fd).unwrap().clone();
                if let Some((needle, errno)) = self.fail_on_fstat_errno.lock().unwrap().as_ref()
                    && path.contains(needle)
                {
                    return Err(std::io::Error::from_raw_os_error(*errno));
                }
                Ok(mode)
            }

            fn add_path_beneath_rule(
                &self,
                ruleset_fd: RawFd,
                _allowed_access: u64,
                parent_fd: RawFd,
            ) -> std::io::Result<()> {
                assert!(self.open_rulesets.lock().unwrap().contains(&ruleset_fd));
                self.assert_locked("landlock_add_rule");
                self.assert_previous_still_open("landlock_add_rule");
                self.add_rule_count.fetch_add(1, AtomicOrdering::SeqCst);
                let path = self
                    .fd_paths
                    .lock()
                    .unwrap()
                    .get(&parent_fd)
                    .unwrap()
                    .0
                    .clone();
                if path == "/"
                    && let Some(hook) = &self.on_first_add_rule
                {
                    hook();
                }
                self.events
                    .lock()
                    .unwrap()
                    .push(Event::AddRule(ruleset_fd, path));
                if self.fail_on_add_rule.load(AtomicOrdering::SeqCst) {
                    return Err(std::io::Error::from_raw_os_error(nix::libc::EINVAL));
                }
                Ok(())
            }

            fn restrict_self(&self, ruleset_fd: RawFd) -> std::io::Result<()> {
                assert!(self.open_rulesets.lock().unwrap().contains(&ruleset_fd));
                self.restrict_self_count
                    .fetch_add(1, AtomicOrdering::SeqCst);
                self.events
                    .lock()
                    .unwrap()
                    .push(Event::RestrictSelf(ruleset_fd));
                if self.fail_on_restrict.load(AtomicOrdering::SeqCst) {
                    return Err(std::io::Error::from_raw_os_error(nix::libc::EPERM));
                }
                Ok(())
            }

            fn close(&self, fd: RawFd) {
                if self.open_rulesets.lock().unwrap().remove(&fd) {
                    self.events.lock().unwrap().push(Event::CloseRuleset(fd));
                } else {
                    self.fd_paths.lock().unwrap().remove(&fd);
                }
            }
        }

        struct FakeRulesetHandle {
            fd: RawFd,
            sys: Arc<FakeLandlock>,
        }

        impl std::fmt::Debug for FakeRulesetHandle {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.debug_struct("FakeRulesetHandle")
                    .field("fd", &self.fd)
                    .finish()
            }
        }

        impl Drop for FakeRulesetHandle {
            fn drop(&mut self) {
                self.sys.close(self.fd);
            }
        }

        let dir = tempfile::tempdir()?;
        let lock_path = dir.path().join(LANDLOCK_LOCK_FILENAME);
        let lock_fd = open_landlock_lock_file_at(&lock_path)?;
        assert_eq!(
            fs_err::metadata(&lock_path)?.permissions().mode() & 0o7777,
            0o600,
            "lock file must be created with mode 0600"
        );
        drop(lock_fd);

        // Tightens overly broad existing permissions back to 0600 and rejects
        // symlinks and directories.
        fs_err::set_permissions(&lock_path, std::fs::Permissions::from_mode(0o644))?;
        drop(open_landlock_lock_file_at(&lock_path)?);
        assert_eq!(
            fs_err::metadata(&lock_path)?.permissions().mode() & 0o7777,
            0o600
        );
        let symlink_lock = dir.path().join("symlink.lock");
        std::os::unix::fs::symlink(&lock_path, &symlink_lock)?;
        assert!(open_landlock_lock_file_at(&symlink_lock).is_err());
        let dir_lock = dir.path().join("dir.lock");
        fs_err::create_dir(&dir_lock)?;
        assert!(open_landlock_lock_file_at(&dir_lock).is_err());

        // Set up workspace parent dir with non-racy mtime (10 s in the past).
        // Scope test ancestors strictly to `dir.path()` and `parent` so
        // concurrent `/tmp` mutations from parallel test processes never cause
        // spurious cache invalidations.
        let parent = dir.path().join("workspaces");
        let ws_a = parent.join("shared-a");
        let ws_b = parent.join("shared-b");
        fs_err::create_dir_all(&ws_a)?;
        fs_err::create_dir_all(&ws_b)?;
        let now_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_secs() as i64;
        set_dir_mtime(&parent, now_secs - 10, 123_456)?;
        set_dir_mtime(dir.path(), now_secs - 10, 123_456)?;

        let scoped_ancestors =
            BTreeSet::from([canonicalize_clean(dir.path()), canonicalize_clean(&parent)]);
        let frozen_key: Arc<StdMutex<Option<LandlockCacheKey>>> = Arc::new(StdMutex::new(None));
        let fake = Arc::new(FakeLandlock::new(lock_path.clone()));
        let cache: LandlockRulesetCache<FakeRulesetHandle> = LandlockRulesetCache::new();
        let fetch = |denies: &[PathBuf]| {
            let sys = Arc::clone(&fake);
            let lp = lock_path.clone();
            let anc_snap = scoped_ancestors.clone();
            let anc_collect = scoped_ancestors.clone();
            let fk = Arc::clone(&frozen_key);
            get_or_build_cached_ruleset(
                &cache,
                fake.as_ref(),
                denies,
                Duration::from_secs(2),
                move |roots| {
                    if let Some(pinned) = fk.lock().unwrap().clone() {
                        return pinned;
                    }
                    let canon_denies: Vec<PathBuf> = roots
                        .iter()
                        .map(|p| canonicalize_clean(p))
                        .collect::<BTreeSet<_>>()
                        .into_iter()
                        .collect();
                    snapshot_landlock_cache_key_for_ancestors(canon_denies, &anc_snap)
                },
                move |canon_denies| {
                    linux_exec_complement_entries_for_ancestors(canon_denies, &anc_collect)
                },
                || open_landlock_lock_file_at(&lp),
                move |fd| FakeRulesetHandle { fd, sys },
            )
        };

        // 1) First build acquires real OS flock across create_ruleset + add_rule
        //    (without calling prctl/restrict_self in the parent), then unlocks.
        let r1 = fetch(std::slice::from_ref(&ws_a))?;
        assert_eq!(r1.fd, 901);
        assert!(!probe_lock_is_held(&lock_path));
        assert_eq!(fake.create_ruleset_count.load(AtomicOrdering::SeqCst), 1);
        assert_eq!(fake.flock_ex_count.load(AtomicOrdering::SeqCst), 1);
        assert_eq!(fake.restrict_self_count.load(AtomicOrdering::SeqCst), 0);
        let add_rules_after_build_1 = fake.add_rule_count.load(AtomicOrdering::SeqCst);
        assert!(add_rules_after_build_1 >= 2);

        // 2) Repeated spawns hit the cache: ZERO add_rule, ZERO create_ruleset,
        //    ZERO flock calls; pre_exec runs only prctl + restrict_self.
        for _ in 0..3 {
            let cached = fetch(std::slice::from_ref(&ws_a))?;
            assert_eq!(cached.fd, r1.fd);
            apply_linux_landlock_restrict_self_with(fake.as_ref(), cached.fd)?;
        }
        assert_eq!(fake.create_ruleset_count.load(AtomicOrdering::SeqCst), 1);
        assert_eq!(fake.flock_ex_count.load(AtomicOrdering::SeqCst), 1);
        assert_eq!(
            fake.add_rule_count.load(AtomicOrdering::SeqCst),
            add_rules_after_build_1,
            "spawn path MUST make zero landlock_add_rule calls on cache hits"
        );
        assert_eq!(fake.restrict_self_count.load(AtomicOrdering::SeqCst), 3);

        // 3) Rebuild with overlap on deny-set change: `r1` (fd 901) MUST stay
        //    open while fd 902 runs create_ruleset + add_rule, AND while an
        //    in-flight spawn holds its Arc clone `r1`.
        *fake.require_open_during_build.lock().unwrap() = Some(r1.fd);
        let r2 = fetch(&[ws_a.clone(), ws_b.clone()])?;
        assert_eq!(r2.fd, 902);
        assert!(!probe_lock_is_held(&lock_path));
        assert!(
            fake.open_rulesets.lock().unwrap().contains(&r1.fd),
            "in-flight Arc clone must keep old ruleset fd open across swap"
        );
        drop(r1);
        assert!(
            !fake.open_rulesets.lock().unwrap().contains(&901),
            "dropping last Arc clone must close old ruleset fd"
        );
        assert!(fake.open_rulesets.lock().unwrap().contains(&r2.fd));

        // 4) Rebuild on ancestor mtime change (with no extra Arc clone): new
        //    sibling file appears in `parent` and `parent` mtime advances; fd 902
        //    MUST stay open throughout fd 903's build and close strictly AFTER
        //    fd 903 releases the flock.
        let r2_fd = r2.fd;
        drop(r2);
        let new_sibling = parent.join("new-sibling-exec");
        fs_err::write(&new_sibling, "#!/bin/sh\necho ok\n")?;
        set_dir_mtime(&parent, now_secs - 5, 123_456)?;
        fake.events.lock().unwrap().clear();
        *fake.require_open_during_build.lock().unwrap() = Some(r2_fd);
        let r3 = fetch(&[ws_a.clone(), ws_b.clone()])?;
        assert_eq!(r3.fd, 903);
        *fake.require_open_during_build.lock().unwrap() = None;
        let events = fake.events.lock().unwrap().clone();
        let lock_un_pos = events
            .iter()
            .position(|e| *e == Event::LockUn)
            .expect("LockUn recorded");
        let close_old_pos = events
            .iter()
            .position(|e| *e == Event::CloseRuleset(r2_fd))
            .expect("old ruleset closed after swap");
        assert!(
            close_old_pos > lock_un_pos,
            "old ruleset {r2_fd} must close strictly after new ruleset build finishes: {events:?}"
        );
        let canon_sibling = canonicalize_clean(&new_sibling)
            .to_string_lossy()
            .into_owned();
        assert!(
            events.contains(&Event::AddRule(r3.fd, canon_sibling)),
            "rebuilt ruleset must include newly created sibling in ancestor dir"
        );

        // 4b) Same-path atomic inode replacement within a racy timestamp tick:
        //     freeze the ancestor stat snapshot to simulate a coarse filesystem
        //     tick where `parent`'s mtime/ctime do not change at all, prove an
        //     unchanged directory still hits the cache, then atomically replace
        //     `new-sibling-exec` (same path, new inode) and prove `(dev, ino)`
        //     validation detects the swap and rebuilds with overlap.
        let racy_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_secs() as i64;
        set_dir_mtime(&parent, racy_secs, 0)?;
        let r3_fd = r3.fd;
        drop(r3);
        let r4 = fetch(&[ws_a.clone(), ws_b.clone()])?;
        assert_eq!(r4.fd, 904);
        assert!(!fake.open_rulesets.lock().unwrap().contains(&r3_fd));
        let racy_built_at = std::time::UNIX_EPOCH + Duration::new(racy_secs as u64, 100_000_000);
        {
            let mut guard = cache.entry.lock();
            let entry = guard.as_mut().unwrap();
            entry.built_at = racy_built_at;
            *frozen_key.lock().unwrap() = Some(entry.key.clone());
        }
        let r4_fd = r4.fd;
        drop(r4);
        // Same key + unchanged inodes -> cache hit (no rebuild).
        let r4_again = fetch(&[ws_a.clone(), ws_b.clone()])?;
        assert_eq!(r4_again.fd, r4_fd);
        drop(r4_again);
        // Keep `built_at` pinned inside the racy tick even if wall clock crossed
        // a second boundary during `r4_again`, then atomically replace
        // `new-sibling-exec` (same path, fresh inode!) while `frozen_key` keeps
        // ancestor stat identical.
        cache.entry.lock().as_mut().unwrap().built_at = racy_built_at;
        let replacement_tmp = dir.path().join("replacement-sibling.tmp");
        fs_err::write(&replacement_tmp, "#!/bin/sh\necho v2\n")?;
        fs_err::rename(&replacement_tmp, &new_sibling)?;
        *fake.require_open_during_build.lock().unwrap() = Some(r4_fd);
        let r5 = fetch(&[ws_a.clone(), ws_b.clone()])?;
        assert_eq!(
            r5.fd, 905,
            "same-path regular-file inode replacement within racy tick must trigger rebuild"
        );
        *fake.require_open_during_build.lock().unwrap() = None;
        *frozen_key.lock().unwrap() = None;

        // 4c) 1-second timestamp granularity (`mtime_nsec == 0`) uses a 1-second
        //     racy window (e.g. 400 ms past mtime is still racy; 2 s past is not).
        let sec_key = LandlockCacheKey {
            denies: vec![ws_a.clone()],
            ancestors: vec![(
                parent.clone(),
                Some(AncestorStat {
                    dev: 1,
                    ino: 2,
                    size: 4096,
                    nlink: 2,
                    mtime: 1_700_000_000,
                    mtime_nsec: 0,
                    ctime: 1_700_000_000,
                    ctime_nsec: 0,
                }),
            )],
        };
        assert!(has_racy_ancestor(
            &sec_key,
            std::time::UNIX_EPOCH + Duration::new(1_700_000_000, 400_000_000),
        ));
        assert!(!has_racy_ancestor(
            &sec_key,
            std::time::UNIX_EPOCH + Duration::new(1_700_000_002, 0),
        ));

        // 5) Error during add_rule closes partial ruleset and releases flock,
        //    leaving the cached ruleset `r5` intact; restrict_self error returns Err.
        fake.fail_on_add_rule.store(true, AtomicOrdering::SeqCst);
        let ws_c = parent.join("shared-c");
        fs_err::create_dir_all(&ws_c)?;
        assert!(fetch(&[ws_a.clone(), ws_b.clone(), ws_c.clone()]).is_err());
        assert!(!probe_lock_is_held(&lock_path));
        assert!(fake.open_rulesets.lock().unwrap().contains(&r5.fd));
        fake.fail_on_add_rule.store(false, AtomicOrdering::SeqCst);

        fake.fail_on_restrict.store(true, AtomicOrdering::SeqCst);
        let restrict_err = apply_linux_landlock_restrict_self_with(fake.as_ref(), r5.fd)
            .expect_err("restrict_self error must fail closed");
        assert_eq!(restrict_err.raw_os_error(), Some(nix::libc::EPERM));
        fake.fail_on_restrict.store(false, AtomicOrdering::SeqCst);
        drop(r5);
        drop(cache.entry.lock().take());

        // 5b) Transient filesystem failures (EMFILE on open_path, EIO on fstat,
        //     ENOENT race on open_path, EMFILE on directory collection) must
        //     NEVER cache an incomplete ruleset, and must recover on the next
        //     call without any ancestor metadata change.
        let tool_sibling = parent.join("unshared-tools");
        fs_err::create_dir_all(&tool_sibling)?;
        set_dir_mtime(&parent, now_secs - 20, 123_456)?;
        set_dir_mtime(dir.path(), now_secs - 20, 123_456)?;
        let canon_tools = canonicalize_clean(&tool_sibling)
            .to_string_lossy()
            .into_owned();

        // EMFILE on open_path -> rejected, nothing cached, recovers cleanly
        // without changing ancestor metadata.
        *fake.fail_on_open_errno.lock().unwrap() =
            Some(("unshared-tools".to_owned(), nix::libc::EMFILE));
        let emfile_err = fetch(&[ws_a.clone(), ws_b.clone(), ws_c.clone()])
            .expect_err("EMFILE on open_path must reject incomplete build");
        assert_eq!(emfile_err.raw_os_error(), Some(nix::libc::EMFILE));
        assert!(cache.entry.lock().is_none());
        assert!(!probe_lock_is_held(&lock_path));
        *fake.fail_on_open_errno.lock().unwrap() = None;

        // EIO on fstat_mode -> rejected, nothing cached.
        *fake.fail_on_fstat_errno.lock().unwrap() =
            Some(("unshared-tools".to_owned(), nix::libc::EIO));
        let fstat_err = fetch(&[ws_a.clone(), ws_b.clone(), ws_c.clone()])
            .expect_err("EIO on fstat_mode must reject incomplete build");
        assert_eq!(fstat_err.raw_os_error(), Some(nix::libc::EIO));
        assert!(cache.entry.lock().is_none());
        assert!(!probe_lock_is_held(&lock_path));
        *fake.fail_on_fstat_errno.lock().unwrap() = None;

        // ENOENT race on open_path -> retained in cache with `reusable = false`
        // so shared inodes stay pinned across child exits, while the next call
        // (with identical ancestor metadata!) treats it as a miss, rebuilds
        // with overlap, installs a reusable complete ruleset including
        // `unshared-tools`, and closes the non-reusable fd strictly after swap.
        *fake.fail_on_open_errno.lock().unwrap() =
            Some(("unshared-tools".to_owned(), nix::libc::ENOENT));
        let oneshot = fetch(&[ws_a.clone(), ws_b.clone(), ws_c.clone()])?;
        let oneshot_fd = oneshot.fd;
        assert!(
            cache.entry.lock().as_ref().is_some_and(|e| !e.reusable),
            "incomplete ENOENT build must stay retained with reusable = false"
        );
        drop(oneshot);
        assert!(
            fake.open_rulesets.lock().unwrap().contains(&oneshot_fd),
            "retained non-reusable ruleset must stay open after caller drops Arc"
        );
        *fake.fail_on_open_errno.lock().unwrap() = None;

        // Recovery with zero ancestor metadata change: rebuilds with overlap
        // (keeping `oneshot_fd` open during rebuild) and caches reusable ruleset.
        fake.events.lock().unwrap().clear();
        *fake.require_open_during_build.lock().unwrap() = Some(oneshot_fd);
        let recovered = fetch(&[ws_a.clone(), ws_b.clone(), ws_c.clone()])?;
        *fake.require_open_during_build.lock().unwrap() = None;
        assert!(
            cache.entry.lock().as_ref().is_some_and(|e| e.reusable),
            "recovered ruleset must be cached as reusable = true"
        );
        assert!(!fake.open_rulesets.lock().unwrap().contains(&oneshot_fd));
        assert!(
            fake.events
                .lock()
                .unwrap()
                .contains(&Event::AddRule(recovered.fd, canon_tools)),
            "recovered ruleset must include previously failed sibling directory"
        );
        drop(recovered);
        drop(cache.entry.lock().take());

        // Transient collect_entries error (e.g. EMFILE in read_dir) -> rejected,
        // nothing cached, recovers without ancestor metadata change.
        let fail_collect = Arc::new(AtomicBool::new(true));
        let fetch_with_collect_fault = || {
            let sys = Arc::clone(&fake);
            let lp = lock_path.clone();
            let anc_snap = scoped_ancestors.clone();
            let anc_collect = scoped_ancestors.clone();
            let fc = Arc::clone(&fail_collect);
            let denies_arg = vec![ws_a.clone(), ws_b.clone(), ws_c.clone()];
            get_or_build_cached_ruleset(
                &cache,
                fake.as_ref(),
                &denies_arg,
                Duration::from_secs(2),
                move |roots| {
                    let canon_denies: Vec<PathBuf> = roots
                        .iter()
                        .map(|p| canonicalize_clean(p))
                        .collect::<BTreeSet<_>>()
                        .into_iter()
                        .collect();
                    snapshot_landlock_cache_key_for_ancestors(canon_denies, &anc_snap)
                },
                move |canon_denies| {
                    if fc.load(AtomicOrdering::SeqCst) {
                        return Err(std::io::Error::from_raw_os_error(nix::libc::EMFILE));
                    }
                    linux_exec_complement_entries_for_ancestors(canon_denies, &anc_collect)
                },
                || open_landlock_lock_file_at(&lp),
                move |fd| FakeRulesetHandle { fd, sys },
            )
        };
        let collect_err = fetch_with_collect_fault()
            .expect_err("transient read_dir EMFILE must reject incomplete build");
        assert_eq!(collect_err.raw_os_error(), Some(nix::libc::EMFILE));
        assert!(cache.entry.lock().is_none());
        fail_collect.store(false, AtomicOrdering::SeqCst);
        let after_collect_recovery = fetch_with_collect_fault()?;
        assert!(cache.entry.lock().is_some());
        drop(after_collect_recovery);
        drop(cache.entry.lock().take());

        // 6) Deterministic cross-fd bounded flock serialization using FakeLandlock
        //    (no real kernel Landlock calls): waiter on a second independent open
        //    file description blocks until holder finishes add_rule + unlock,
        //    and a short timeout returns `ErrorKind::TimedOut` instead of wedging.
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let release_rx = StdMutex::new(release_rx);
        let in_flight = Arc::new(AtomicUsize::new(0));
        let max_in_flight = Arc::new(AtomicUsize::new(0));
        let waiter_entered = Arc::new(AtomicBool::new(false));

        let mut holder = FakeLandlock::new(lock_path.clone());
        holder.in_flight = Some(in_flight.clone());
        holder.max_in_flight = Some(max_in_flight.clone());
        holder.on_first_add_rule = Some(Box::new(move || {
            entered_tx.send(()).unwrap();
            release_rx.lock().unwrap().recv().unwrap();
        }));

        let waiter_entered_hook = waiter_entered.clone();
        let mut waiter = FakeLandlock::new(lock_path.clone());
        waiter.in_flight = Some(in_flight.clone());
        waiter.max_in_flight = Some(max_in_flight.clone());
        waiter.on_first_add_rule = Some(Box::new(move || {
            waiter_entered_hook.store(true, AtomicOrdering::SeqCst);
        }));

        let holder_fd = open_landlock_lock_file_at(&lock_path)?;
        let waiter_fd = open_landlock_lock_file_at(&lock_path)?;
        let timeout_fd = open_landlock_lock_file_at(&lock_path)?;
        let entries = vec![
            ComplementEntry {
                cpath: CString::new("/fake/dir")?,
                dev: 1,
                ino: 10,
            },
            ComplementEntry {
                cpath: CString::new("/fake/file")?,
                dev: 1,
                ino: 11,
            },
        ];
        let entries_h = entries.clone();
        let entries_w = entries.clone();
        let t1 = std::thread::spawn(move || -> std::io::Result<()> {
            let (r, _) = build_linux_landlock_ruleset_with(
                &holder,
                &entries_h,
                holder_fd.as_raw_fd(),
                Duration::from_secs(2),
            )?;
            holder.close(r);
            Ok(())
        });
        entered_rx.recv().unwrap();
        // While holder holds flock, a tightly bounded build fails closed with TimedOut.
        let timeout_fake = FakeLandlock::new(lock_path.clone());
        let timeout_err = build_linux_landlock_ruleset_with(
            &timeout_fake,
            &entries,
            timeout_fd.as_raw_fd(),
            Duration::from_millis(30),
        )
        .expect_err("contended flock past timeout must fail closed with TimedOut");
        assert_eq!(timeout_err.kind(), std::io::ErrorKind::TimedOut);

        let t2 = std::thread::spawn(move || -> std::io::Result<()> {
            let (r, _) = build_linux_landlock_ruleset_with(
                &waiter,
                &entries_w,
                waiter_fd.as_raw_fd(),
                Duration::from_secs(2),
            )?;
            waiter.close(r);
            Ok(())
        });
        std::thread::sleep(Duration::from_millis(50));
        assert!(
            !waiter_entered.load(AtomicOrdering::SeqCst),
            "waiter must block on flock while holder is inside Landlock rule setup"
        );
        release_tx.send(()).unwrap();
        t1.join().unwrap()?;
        t2.join().unwrap()?;
        assert!(waiter_entered.load(AtomicOrdering::SeqCst));
        assert_eq!(max_in_flight.load(AtomicOrdering::SeqCst), 1);
        assert!(!probe_lock_is_held(&lock_path));
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable()
    -> Result<()> {
        use std::os::unix::{fs::PermissionsExt as _, io::AsRawFd as _};

        const MODE_ENV: &str = "RIVER_PILOT_TEST_LANDLOCK_LOCK_MODE";
        const SHARED_WS_ENV: &str = "RIVER_PILOT_TEST_LANDLOCK_SHARED_WS";
        const MARKER_ENV: &str = "RIVER_PILOT_TEST_LANDLOCK_MARKER";
        const WRAPPER_ENV: &str = "RIVER_PILOT_TEST_LANDLOCK_WRAPPER";

        if let Some(mode) = std::env::var_os(MODE_ENV) {
            let git_bin = "git";
            let gh_bin = "gh";
            match mode.to_str() {
                Some("unshared") => {
                    assert!(!has_shared_workspaces());
                    assert_eq!(LANDLOCK_PRE_EXEC_ATTACHED.load(Ordering::Acquire), 0);
                    let out = command(git_bin).await?.arg("--version").output().await?;
                    assert!(out.status.success());
                    let out = grouped(git_bin)
                        .await?
                        .arg("--version")
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert!(out.status.success());
                    let out = grouped_blocking(git_bin)?
                        .arg("--version")
                        .output_blocking(None, Leftovers::Kill)?;
                    assert!(out.status.success());
                    assert_eq!(
                        LANDLOCK_PRE_EXEC_ATTACHED.load(Ordering::Acquire),
                        0,
                        "non-sharer must attach no Landlock pre_exec hook (keeps posix_spawn)"
                    );
                    assert!(
                        CACHED_LANDLOCK_RULESET.entry.lock().is_none(),
                        "non-sharer must never build a Landlock ruleset"
                    );
                }
                Some("shared_creates_0600_lock") => {
                    let ws = PathBuf::from(std::env::var_os(SHARED_WS_ENV).unwrap());
                    let wrapper = PathBuf::from(std::env::var_os(WRAPPER_ENV).unwrap());
                    register_shared_workspace(&ws);
                    assert!(has_shared_workspaces());
                    let out = grouped(git_bin)
                        .await?
                        .arg("--version")
                        .output(None, Leftovers::Kill)
                        .await?;
                    assert!(
                        out.status.success(),
                        "git --version must succeed with cached Landlock ruleset: {}",
                        String::from_utf8_lossy(&out.stderr)
                    );
                    if kernel_no_exec_supported().is_ok() {
                        let cached_fd = CACHED_LANDLOCK_RULESET
                            .entry
                            .lock()
                            .as_ref()
                            .expect("cached Landlock ruleset fd present")
                            .ruleset
                            .as_raw_fd();
                        // SAFETY: read-only F_GETFD query on open cached ruleset fd.
                        let flags = unsafe { nix::libc::fcntl(cached_fd, nix::libc::F_GETFD) };
                        assert!(
                            flags >= 0 && (flags & nix::libc::FD_CLOEXEC) != 0,
                            "cached Landlock ruleset fd must keep FD_CLOEXEC set (flags={flags})"
                        );
                        // Second spawn must NOT inherit any Landlock ruleset fd.
                        let fd_probe = grouped(&wrapper)
                            .await?
                            .output(None, Leftovers::Kill)
                            .await?;
                        assert!(
                            fd_probe.status.success(),
                            "child must not inherit cached ruleset fd: stdout={} stderr={}",
                            String::from_utf8_lossy(&fd_probe.stdout),
                            String::from_utf8_lossy(&fd_probe.stderr)
                        );
                        assert_eq!(
                            String::from_utf8_lossy(&fd_probe.stdout).trim(),
                            "closed",
                            "cached ruleset fd must be closed on exec in spawned child"
                        );
                        assert_eq!(LANDLOCK_PRE_EXEC_ATTACHED.load(Ordering::Acquire), 2);
                    }
                }
                Some("lock_unavailable_fails_closed") => {
                    let ws = PathBuf::from(std::env::var_os(SHARED_WS_ENV).unwrap());
                    let marker = PathBuf::from(std::env::var_os(MARKER_ENV).unwrap());
                    register_shared_workspace(&ws);
                    if kernel_no_exec_supported().is_ok() {
                        for (label, res) in [
                            ("command(git)", command(git_bin).await.map(|_| ())),
                            ("grouped(git)", grouped(git_bin).await.map(|_| ())),
                            (
                                "grouped_blocking(git)",
                                grouped_blocking(git_bin).map(|_| ()),
                            ),
                            ("command(gh)", command(gh_bin).await.map(|_| ())),
                            ("grouped(ssh)", grouped("ssh").await.map(|_| ())),
                        ] {
                            let err = res.expect_err(&format!(
                                "{label} must fail closed when Landlock lock cannot be opened"
                            ));
                            let msg = format!("{err:#}");
                            assert!(
                                msg.contains("Linux Landlock ruleset"),
                                "{label} unexpected error: {msg}"
                            );
                        }
                        assert!(!marker.exists(), "refused binaries must never execute");
                    }
                }
                Some("cross_profile_lock_hold") => {
                    use std::io::{Read as _, Write as _};
                    let ready_file = PathBuf::from(std::env::var_os(MARKER_ENV).unwrap());
                    let path = linux_landlock_lock_path()?;
                    let fd = open_linux_landlock_lock_fd()?;
                    assert!(
                        flock_try_exclusive(fd.as_raw_fd())?,
                        "holder must acquire UID-shared Landlock lock"
                    );
                    let ready_tmp = ready_file.with_extension("tmp");
                    fs_err::write(&ready_tmp, path.to_string_lossy().as_bytes())?;
                    fs_err::rename(&ready_tmp, &ready_file)?;
                    let mut buf = [0u8; 1];
                    let _ = std::io::stdin().read(&mut buf);
                    flock_unlock_retry(fd.as_raw_fd())?;
                    let _ = std::io::stdout().flush();
                }
                Some("cross_profile_lock_probe") => {
                    let expected_path = PathBuf::from(std::env::var_os(MARKER_ENV).unwrap());
                    let expect_contended =
                        std::env::var_os(WRAPPER_ENV).as_deref() == Some(OsStr::new("contended"));
                    let actual_path = linux_landlock_lock_path()?;
                    assert_eq!(
                        actual_path, expected_path,
                        "different profile environments under the same UID must resolve to the exact same lock file"
                    );
                    let fd = open_linux_landlock_lock_fd()?;
                    let acquired = flock_try_exclusive(fd.as_raw_fd())?;
                    if expect_contended {
                        assert!(
                            !acquired,
                            "second profile process must contend on the same UID-scoped flock"
                        );
                    } else {
                        assert!(
                            acquired,
                            "second profile process must acquire flock once first profile releases it"
                        );
                        flock_unlock_retry(fd.as_raw_fd())?;
                    }
                }
                other => panic!("unknown test mode: {other:?}"),
            }
            return Ok(());
        }

        let dir = tempfile::tempdir()?;
        let shared_ws = dir.path().join("shared-ws");
        fs_err::create_dir_all(&shared_ws)?;
        let base_path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".to_owned());

        // Case A: nothing shared -> no lock file, no ruleset, no pre_exec.
        let unshared_runtime = dir.path().join("unshared-runtime");
        let unshared_data = dir.path().join("unshared-data");
        let unshared_home = dir.path().join("unshared-home");
        for d in [&unshared_runtime, &unshared_data, &unshared_home] {
            fs_err::create_dir_all(d)?;
        }
        let out_a = timeout(
            Duration::from_secs(15),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable",
                    "--nocapture",
                ])
                .env(MODE_ENV, "unshared")
                .env("XDG_RUNTIME_DIR", &unshared_runtime)
                .env("RIVER_PILOT_TEST_USER_RUNTIME_DIR", &unshared_runtime)
                .env("XDG_DATA_HOME", &unshared_data)
                .env("HOME", &unshared_home)
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        let stdout_a = String::from_utf8_lossy(&out_a.stdout);
        assert!(
            out_a.status.success() && stdout_a.contains("1 passed;"),
            "unshared child failed or matched 0 tests:\n{stdout_a}\n{}",
            String::from_utf8_lossy(&out_a.stderr)
        );
        for candidate in [
            unshared_runtime.join(LANDLOCK_LOCK_FILENAME),
            unshared_data
                .join("river-pilot")
                .join(LANDLOCK_LOCK_FILENAME),
            unshared_home
                .join(".local/share/river-pilot")
                .join(LANDLOCK_LOCK_FILENAME),
        ] {
            assert!(
                !candidate.exists(),
                "lock file must not be touched when nothing is shared: {}",
                candidate.display()
            );
        }

        // Case B: shared workspace active -> creates 0600 lock file, caches
        // O_CLOEXEC ruleset fd, and never leaks ruleset fd into child.
        let shared_runtime = dir.path().join("shared-runtime");
        let probe_dir = dir.path().join("probe-dir");
        fs_err::create_dir_all(&shared_runtime)?;
        fs_err::create_dir_all(&probe_dir)?;
        let wrapper_git = probe_dir.join("git");
        script(
            &wrapper_git,
            "for f in /proc/self/fd/*; do\n  t=$(readlink \"$f\" 2>/dev/null || true)\n  case \"$t\" in *landlock-ruleset*) echo \"leaked:$f->$t\"; exit 1;; esac\ndone\necho closed",
        )?;
        let out_b = timeout(
            Duration::from_secs(15),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable",
                    "--nocapture",
                ])
                .env(MODE_ENV, "shared_creates_0600_lock")
                .env(SHARED_WS_ENV, &shared_ws)
                .env(WRAPPER_ENV, &wrapper_git)
                .env("XDG_RUNTIME_DIR", &shared_runtime)
                .env("RIVER_PILOT_TEST_USER_RUNTIME_DIR", &shared_runtime)
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        let stdout_b = String::from_utf8_lossy(&out_b.stdout);
        assert!(
            out_b.status.success() && stdout_b.contains("1 passed;"),
            "shared child failed or matched 0 tests:\n{stdout_b}\n{}",
            String::from_utf8_lossy(&out_b.stderr)
        );
        if kernel_no_exec_supported().is_ok() {
            let created_lock = shared_runtime.join(LANDLOCK_LOCK_FILENAME);
            assert!(
                created_lock.is_file(),
                "lock file must be created when a shared workspace is active"
            );
            assert_eq!(
                fs_err::metadata(&created_lock)?.permissions().mode() & 0o7777,
                0o600
            );
        }

        // Case C: lock file cannot be opened (directory or symlink at lock path)
        // -> fail closed for automatic git, gh, and ssh.
        let fake_bin = dir.path().join("fake-bin");
        fs_err::create_dir_all(&fake_bin)?;
        let marker = dir.path().join("should-not-run");
        for tool in ["git", "gh", "ssh"] {
            script(
                &fake_bin.join(tool),
                &format!("touch '{}'", marker.display()),
            )?;
        }
        for kind in ["dir", "symlink"] {
            let bad_runtime = dir.path().join(format!("bad-runtime-{kind}"));
            fs_err::create_dir_all(&bad_runtime)?;
            let bad_lock = bad_runtime.join(LANDLOCK_LOCK_FILENAME);
            if kind == "dir" {
                fs_err::create_dir(&bad_lock)?;
            } else {
                std::os::unix::fs::symlink(dir.path().join("target.lock"), &bad_lock)?;
            }
            let out_c = timeout(
                Duration::from_secs(15),
                Command::new(std::env::current_exe()?)
                    .args([
                        "--exact",
                        "environment::tests::no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable",
                        "--nocapture",
                    ])
                    .env(MODE_ENV, "lock_unavailable_fails_closed")
                    .env(SHARED_WS_ENV, &shared_ws)
                    .env(MARKER_ENV, &marker)
                    .env("PATH", format!("{}:{base_path}", fake_bin.display()))
                    .env("XDG_RUNTIME_DIR", &bad_runtime)
                    .env("RIVER_PILOT_TEST_USER_RUNTIME_DIR", &bad_runtime)
                    .kill_on_drop(true)
                    .output(),
            )
            .await??;
            let stdout_c = String::from_utf8_lossy(&out_c.stdout);
            assert!(
                out_c.status.success() && stdout_c.contains("1 passed;"),
                "fail-closed child ({kind}) failed or matched 0 tests:\n{stdout_c}\n{}",
                String::from_utf8_lossy(&out_c.stderr)
            );
            assert!(!marker.exists());
        }

        // Case D: `landlock_restrict_self` failure inside `pre_exec` fails closed
        // (spawn returns Err and the target binary never executes).
        if kernel_no_exec_supported().is_ok() {
            let restrict_marker = dir.path().join("restrict-fail-marker");
            let probe = dir.path().join("restrict-probe");
            script(&probe, &format!("touch '{}'", restrict_marker.display()))?;
            let mut bad_cmd = std::process::Command::new(&probe);
            // SAFETY: calls only prctl + landlock_restrict_self(-1) in child.
            unsafe {
                std::os::unix::process::CommandExt::pre_exec(&mut bad_cmd, || {
                    apply_linux_landlock_restrict_self(-1)
                });
            }
            let err = bad_cmd
                .output()
                .expect_err("invalid ruleset fd in pre_exec must fail closed");
            assert_eq!(err.raw_os_error(), Some(nix::libc::EBADF));
            assert!(
                !restrict_marker.exists(),
                "target binary must never execute when landlock_restrict_self fails"
            );
        }

        // Case E: Two processes under the same UID with completely different
        // per-profile environments (`XDG_RUNTIME_DIR`, `XDG_DATA_HOME`, `HOME`,
        // `RIVER_PILOT_HOME`) must resolve to the exact same UID-scoped lock
        // file and contend on its `flock` (zero Landlock syscalls run here).
        let uid_runtime = dir.path().join("uid-shared-runtime");
        let prof_a_xdg = dir.path().join("prof-a-xdg");
        let prof_a_data = dir.path().join("prof-a-data");
        let prof_a_home = dir.path().join("prof-a-home");
        let prof_b_xdg = dir.path().join("prof-b-xdg");
        let prof_b_data = dir.path().join("prof-b-data");
        let prof_b_home = dir.path().join("prof-b-home");
        for d in [
            &uid_runtime,
            &prof_a_xdg,
            &prof_a_data,
            &prof_a_home,
            &prof_b_xdg,
            &prof_b_data,
            &prof_b_home,
        ] {
            fs_err::create_dir_all(d)?;
        }
        let expected_lock_path = uid_runtime.join(LANDLOCK_LOCK_FILENAME);
        let ready_file = dir.path().join("holder-ready");
        let mut holder = Command::new(std::env::current_exe()?)
            .args([
                "--exact",
                "environment::tests::no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable",
                "--nocapture",
            ])
            .env(MODE_ENV, "cross_profile_lock_hold")
            .env(MARKER_ENV, &ready_file)
            .env("RIVER_PILOT_TEST_USER_RUNTIME_DIR", &uid_runtime)
            .env("XDG_RUNTIME_DIR", &prof_a_xdg)
            .env("XDG_DATA_HOME", &prof_a_data)
            .env("HOME", &prof_a_home)
            .env("RIVER_PILOT_HOME", prof_a_home.join("profile-a"))
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let holder_stdin = holder.stdin.take().unwrap();
        let wait_deadline = std::time::Instant::now() + Duration::from_secs(10);
        while !ready_file.exists() {
            assert!(
                std::time::Instant::now() < wait_deadline,
                "cross-profile lock holder did not become ready"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let held_path = PathBuf::from(fs_err::read_to_string(&ready_file)?);
        assert_eq!(held_path, expected_lock_path);

        // Profile B has different XDG_RUNTIME_DIR / XDG_DATA_HOME / HOME /
        // RIVER_PILOT_HOME -> MUST still contend on the same lock file!
        let probe_contended = timeout(
            Duration::from_secs(15),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable",
                    "--nocapture",
                ])
                .env(MODE_ENV, "cross_profile_lock_probe")
                .env(MARKER_ENV, &expected_lock_path)
                .env(WRAPPER_ENV, "contended")
                .env("RIVER_PILOT_TEST_USER_RUNTIME_DIR", &uid_runtime)
                .env("XDG_RUNTIME_DIR", &prof_b_xdg)
                .env("XDG_DATA_HOME", &prof_b_data)
                .env("HOME", &prof_b_home)
                .env("RIVER_PILOT_HOME", prof_b_home.join("profile-b"))
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        let stdout_e1 = String::from_utf8_lossy(&probe_contended.stdout);
        assert!(
            probe_contended.status.success() && stdout_e1.contains("1 passed;"),
            "cross-profile contention probe failed:\n{stdout_e1}\n{}",
            String::from_utf8_lossy(&probe_contended.stderr)
        );

        // Release Profile A's lock -> Profile B now acquires the same lock.
        drop(holder_stdin);
        let holder_out = timeout(Duration::from_secs(10), holder.wait_with_output()).await??;
        let stdout_h = String::from_utf8_lossy(&holder_out.stdout);
        assert!(
            holder_out.status.success() && stdout_h.contains("1 passed;"),
            "cross-profile holder failed:\n{stdout_h}\n{}",
            String::from_utf8_lossy(&holder_out.stderr)
        );
        let probe_free = timeout(
            Duration::from_secs(15),
            Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "environment::tests::no_landlock_lock_file_touched_when_unshared_and_fails_closed_when_lock_unavailable",
                    "--nocapture",
                ])
                .env(MODE_ENV, "cross_profile_lock_probe")
                .env(MARKER_ENV, &expected_lock_path)
                .env(WRAPPER_ENV, "free")
                .env("RIVER_PILOT_TEST_USER_RUNTIME_DIR", &uid_runtime)
                .env("XDG_RUNTIME_DIR", &prof_b_xdg)
                .env("XDG_DATA_HOME", &prof_b_data)
                .env("HOME", &prof_b_home)
                .env("RIVER_PILOT_HOME", prof_b_home.join("profile-b"))
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        let stdout_e2 = String::from_utf8_lossy(&probe_free.stdout);
        assert!(
            probe_free.status.success() && stdout_e2.contains("1 passed;"),
            "cross-profile release probe failed:\n{stdout_e2}\n{}",
            String::from_utf8_lossy(&probe_free.stderr)
        );
        Ok(())
    }
}
