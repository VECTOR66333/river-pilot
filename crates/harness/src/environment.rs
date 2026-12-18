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
fn linux_exec_complement_paths(deny_roots: &[PathBuf]) -> Vec<PathBuf> {
    let denies: Vec<PathBuf> = deny_roots
        .iter()
        .map(|p| canonicalize_clean(p))
        .filter(|p| p.is_absolute() && p != Path::new("/"))
        .collect();
    if denies.is_empty() {
        return vec![PathBuf::from("/")];
    }
    let mut ancestors = BTreeSet::new();
    for d in &denies {
        let mut cur = d.parent();
        while let Some(a) = cur {
            ancestors.insert(a.to_path_buf());
            cur = a.parent();
        }
    }
    let mut allowed = BTreeSet::new();
    for dir in &ancestors {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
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
            let is_dir_or_file = match ft {
                Some(ft) if !ft.is_symlink() => ft.is_dir() || ft.is_file(),
                _ => p.is_dir() || p.is_file(),
            };
            if is_dir_or_file {
                allowed.insert(canon);
            }
        }
    }
    allowed.into_iter().collect()
}

#[cfg(target_os = "linux")]
fn linux_exec_complement_cpaths(deny_roots: &[PathBuf]) -> Vec<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt as _;
    linux_exec_complement_paths(deny_roots)
        .into_iter()
        .filter_map(|p| std::ffi::CString::new(p.as_os_str().as_bytes()).ok())
        .collect()
}

/// Async-signal-safe Landlock ABI >= 2 (`EXECUTE | REFER`) restriction used by
/// BOTH the `tool_parent` `NO_EXEC_FLAG` helper and the `pre_exec` fallback.
/// Expects pre-built NUL-terminated `cpaths` (zero allocation inside
/// `pre_exec`) and opens/closes one `O_PATH | O_CLOEXEC` descriptor at a time
/// so peak fd usage is O(1) even when an ancestor like `/tmp` has thousands of
/// siblings.
#[cfg(target_os = "linux")]
fn apply_linux_landlock_cpaths(cpaths: &[std::ffi::CString]) -> std::io::Result<()> {
    // SAFETY: prctl, open, close, and Landlock syscalls are async-signal-safe
    // and operate only on stack structs and pre-built CStrings.
    unsafe {
        if nix::libc::prctl(nix::libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
            return Err(std::io::Error::last_os_error());
        }
        let attr = LandlockRulesetAttrV1 {
            handled_access_fs: LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_REFER,
        };
        let ruleset_fd = nix::libc::syscall(
            nix::libc::SYS_landlock_create_ruleset,
            (&raw const attr).cast::<nix::libc::c_void>(),
            std::mem::size_of::<LandlockRulesetAttrV1>(),
            0u32,
        ) as i32;
        if ruleset_fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let root_fd = nix::libc::open(c"/".as_ptr(), nix::libc::O_PATH | nix::libc::O_CLOEXEC);
        if root_fd < 0 {
            let err = std::io::Error::last_os_error();
            let _ = nix::libc::close(ruleset_fd);
            return Err(err);
        }
        let root_rule = LandlockPathBeneathAttr {
            allowed_access: LANDLOCK_ACCESS_FS_REFER,
            parent_fd: root_fd,
        };
        let root_rc = nix::libc::syscall(
            nix::libc::SYS_landlock_add_rule,
            ruleset_fd,
            LANDLOCK_RULE_PATH_BENEATH,
            (&raw const root_rule).cast::<nix::libc::c_void>(),
            0u32,
        );
        let root_err = std::io::Error::last_os_error();
        let _ = nix::libc::close(root_fd);
        if root_rc != 0 {
            let _ = nix::libc::close(ruleset_fd);
            return Err(root_err);
        }
        for cpath in cpaths {
            let fd = nix::libc::open(cpath.as_ptr(), nix::libc::O_PATH | nix::libc::O_CLOEXEC);
            if fd < 0 {
                continue;
            }
            let mut st: nix::libc::stat = std::mem::zeroed();
            if nix::libc::fstat(fd, &raw mut st) != 0 {
                let _ = nix::libc::close(fd);
                continue;
            }
            let allowed_access = match st.st_mode & nix::libc::S_IFMT {
                nix::libc::S_IFDIR => LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_REFER,
                nix::libc::S_IFREG => LANDLOCK_ACCESS_FS_EXECUTE,
                _ => {
                    let _ = nix::libc::close(fd);
                    continue;
                }
            };
            let rule = LandlockPathBeneathAttr {
                allowed_access,
                parent_fd: fd,
            };
            let rc = nix::libc::syscall(
                nix::libc::SYS_landlock_add_rule,
                ruleset_fd,
                LANDLOCK_RULE_PATH_BENEATH,
                (&raw const rule).cast::<nix::libc::c_void>(),
                0u32,
            );
            let err = std::io::Error::last_os_error();
            let _ = nix::libc::close(fd);
            if rc != 0 {
                let _ = nix::libc::close(ruleset_fd);
                return Err(err);
            }
        }
        let rc = nix::libc::syscall(nix::libc::SYS_landlock_restrict_self, ruleset_fd, 0u32);
        let err = std::io::Error::last_os_error();
        let _ = nix::libc::close(ruleset_fd);
        if rc != 0 {
            return Err(err);
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub(crate) fn apply_linux_landlock_no_exec_denies(deny_roots: &[PathBuf]) -> std::io::Result<()> {
    let cpaths = linux_exec_complement_cpaths(deny_roots);
    apply_linux_landlock_cpaths(&cpaths)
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
/// Landlock ABI >= 2 via `tool_parent`'s `NO_EXEC_FLAG` `posix_spawn` helper
/// or `pre_exec` fallback; macOS `/usr/bin/sandbox-exec`; Windows / missing
/// kernel sandbox W2 minimal pinned binary + sanitized `PATH`, with shared
/// repositories failing closed at repo-aware call sites).
fn build_pinned_launcher<T>(
    #[cfg(unix)] program: &OsStr,
    pinned: &Path,
    effective_path: Option<&OsStr>,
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
    if has_shared_workspaces() && kernel_no_exec_supported().is_ok() {
        let denies: Vec<PathBuf> = SHARED_WORKSPACES.lock().iter().cloned().collect();
        if let Some(helper) = crate::tool_parent::program() {
            let mut out = make(helper);
            let cmd = as_std(&mut out);
            cmd.arg(crate::tool_parent::NO_EXEC_FLAG)
                .arg("--")
                .arg(pinned)
                .env(
                    crate::tool_parent::NO_EXEC_DENY_COUNT_ENV,
                    denies.len().to_string(),
                )
                .env(crate::tool_parent::NO_EXEC_ARG0_ENV, program);
            for (idx, path) in denies.iter().enumerate() {
                cmd.env(
                    format!("{}{idx}", crate::tool_parent::NO_EXEC_DENY_ENV),
                    path,
                );
            }
            if let Some(p) = clean_path {
                cmd.env("PATH", p);
            }
            return Ok(out);
        }
        let cpaths = linux_exec_complement_cpaths(&denies);
        let mut out = make(pinned);
        let cmd = as_std(&mut out);
        std::os::unix::process::CommandExt::arg0(cmd, program);
        if let Some(p) = clean_path {
            cmd.env("PATH", p);
        }
        // SAFETY: closure runs only prctl, open, close, and Landlock syscalls
        // on pre-built CStrings (zero allocation, O(1) open descriptors).
        unsafe {
            std::os::unix::process::CommandExt::pre_exec(cmd, move || {
                apply_linux_landlock_cpaths(&cpaths)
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

fn build_grouped(
    program: &OsStr,
    path: Option<&OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Grouped> {
    let effective_path = path_override.or(path);
    if let Some(pinned) = resolve_pinned_program(program, path, path_override)? {
        fn make_grouped(p: &Path) -> Grouped {
            Grouped::new(p)
        }
        return build_pinned_launcher(
            #[cfg(unix)]
            program,
            &pinned,
            effective_path,
            make_grouped,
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
    build_grouped(program.as_ref(), subprocess_path().await?, None)
}

/// Like [`grouped`], honoring an explicit caller `PATH` override (e.g.
/// `credentials` tests) while still refusing binaries inside shared workspaces.
pub async fn grouped_with_env_path(
    program: impl AsRef<OsStr>,
    path_override: Option<&OsStr>,
) -> Result<Grouped> {
    build_grouped(program.as_ref(), subprocess_path().await?, path_override)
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
    build_grouped(program.as_ref(), path, path_override)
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
}
