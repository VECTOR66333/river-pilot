//! The daemon's limit on open files.
//!
//! The daemon holds files open for every tool command that is running (its
//! output), for every model call and connection (a socket), and for the
//! store. A process starts with the soft limit its launcher gives it, and
//! that can be small: 256 under macOS's launchd, 1,024 under most Linux
//! service managers. On a host running many tool commands at once the
//! daemon reached it, and from then no thread could start a command ("Too
//! many open files") until others ended.
//!
//! `raise` lifts the soft limit when the daemon starts, toward the hard
//! limit and no further than `CEILING`. It never lowers a limit, and a
//! system that refuses, whether to say what the limit is or to change it,
//! is logged and left as it was: the daemon runs either way.
//!
//! The programs the daemon starts inherit its limit, tool commands among
//! them. They are started in several places, and a limit put back in some
//! of them and missed in others would be harder to reason about than one
//! limit for the daemon and all it runs. That is also why `CEILING` is
//! modest rather than the hard limit, which can be millions or none at all:
//! a program that walks every descriptor it could have open, or sizes a
//! table by the limit, stays cheap.

/// The most open files `raise` asks for: 64 times launchd's default, room
/// for thousands of tool commands at once.
pub const CEILING: u64 = 16_384;

/// The bound to take for a process when macOS will not say what it is
/// (`per_process`): its `OPEN_MAX`, a conservative stand-in.
#[cfg(target_os = "macos")]
const MACOS_OPEN_MAX: u64 = 10_240;

/// The soft limit to ask for, or `None` to leave the limit as it is.
///
/// `soft` and `hard` are the limits as the system reports them, `None` for
/// no limit. `per_process` is the most open files the system gives one
/// process whatever its limits say, where it has such a bound
/// (`kern.maxfilesperproc` on macOS, where a soft limit above it, "no
/// limit" included, gains nothing).
///
/// The answer is the least of `CEILING`, `hard` and `per_process`, and only
/// when that is above `soft`: a limit is never lowered.
pub fn target(soft: Option<u64>, hard: Option<u64>, per_process: Option<u64>) -> Option<u64> {
    let soft = soft?;
    let target = CEILING
        .min(hard.unwrap_or(u64::MAX))
        .min(per_process.unwrap_or(u64::MAX));
    (target > soft).then_some(target)
}

/// The most open files this system gives one process whatever its limits
/// say, or `None` where it has no such bound.
#[cfg(target_os = "macos")]
pub(crate) fn per_process() -> Option<u64> {
    let mut value: libc::c_int = 0;
    let mut size = std::mem::size_of::<libc::c_int>();
    // SAFETY: the name is NUL-terminated, and `value` and `size` are valid
    // for the one `c_int` that `size` announces; nothing is written back to
    // the system.
    let read = unsafe {
        libc::sysctlbyname(
            c"kern.maxfilesperproc".as_ptr(),
            (&raw mut value).cast(),
            &raw mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    let most = if read == 0 {
        u64::try_from(value).ok().filter(|most| *most > 0)
    } else {
        None
    };
    Some(most.unwrap_or(MACOS_OPEN_MAX))
}

/// The most open files this system gives one process whatever its limits
/// say, or `None` where it has no such bound.
#[cfg(all(unix, not(target_os = "macos")))]
pub(crate) fn per_process() -> Option<u64> {
    None
}

/// This process's soft and hard limits on open files, `None` for no limit,
/// or why the system would not say.
///
/// The read is checked: a sandbox may refuse it, and the limits are then
/// unknown, not whatever the buffer held.
#[cfg(unix)]
pub(crate) fn limits() -> std::io::Result<(Option<u64>, Option<u64>)> {
    let mut limits = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: `limits` is a valid `rlimit` for the system to fill.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &raw mut limits) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok((finite(limits.rlim_cur), finite(limits.rlim_max)))
}

/// A limit as the system reports it, `None` for no limit.
#[cfg(unix)]
pub(crate) fn finite(limit: libc::rlim_t) -> Option<u64> {
    #[allow(
        clippy::useless_conversion,
        reason = "`rlim_t` is narrower than `u64` on some targets"
    )]
    let value = u64::from(limit);
    (limit != libc::RLIM_INFINITY).then_some(value)
}

/// Raises this process's soft limit on open files as far as `target`
/// allows, and logs the limit now in effect. Call it once, as the daemon
/// starts.
#[cfg(unix)]
pub fn raise() {
    raise_from(limits());
}

/// `raise`, from the limits as they were read: when the system would not
/// say what they are, nothing is asked of it and the limit stays.
#[cfg(unix)]
pub(crate) fn raise_from(read: std::io::Result<(Option<u64>, Option<u64>)>) {
    use rustix::process::{Resource, Rlimit, setrlimit};
    use tracing::{info, warn};

    let (was, hard) = match read {
        Ok(limits) => limits,
        Err(error) => {
            warn!(%error, "reading the open file limit; leaving it as it is");
            return;
        }
    };
    let mut now = was;
    if let Some(soft) = target(was, hard, per_process()) {
        let asked = Rlimit {
            current: Some(soft),
            maximum: hard,
        };
        match setrlimit(Resource::Nofile, asked) {
            Ok(()) => now = Some(soft),
            Err(error) => warn!(%error, asked = soft, "raising the open file limit"),
        }
    }
    info!(
        soft = %describe(now),
        hard = %describe(hard),
        was = %describe(was),
        "open file limit"
    );
}

/// Nothing to raise: Windows has no such limit on a process's handles.
#[cfg(not(unix))]
pub fn raise() {}

/// A limit as the log shows it.
#[cfg(unix)]
fn describe(limit: Option<u64>) -> String {
    limit.map_or_else(|| "none".to_owned(), |limit| limit.to_string())
}
