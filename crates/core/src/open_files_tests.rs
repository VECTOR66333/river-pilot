use crate::open_files::{CEILING, target};

#[test]
fn a_launchd_default_is_raised_to_the_ceiling() {
    // macOS under launchd: 256 open files, no hard limit, and a bound for
    // one process far above the ceiling.
    assert_eq!(target(Some(256), None, Some(138_240)), Some(CEILING));
}

#[test]
fn macos_is_never_asked_for_more_than_it_gives_one_process() {
    // No hard limit does not mean any soft limit: macOS gives a process no
    // more than its bound, so the bound is the most that is asked for.
    assert_eq!(target(Some(256), None, Some(10_240)), Some(10_240));
    for per_process in [1_024, 10_240, 61_440, 138_240, u64::MAX] {
        let asked = target(Some(256), None, Some(per_process)).expect("256 is below every bound");
        assert!(asked <= per_process, "{asked} above {per_process}");
        assert!(asked <= CEILING, "{asked} above the ceiling");
    }
}

#[test]
fn a_linux_service_default_is_raised_to_the_ceiling() {
    // Linux under a service manager: 1,024 soft, a hard limit in the
    // hundreds of thousands, and no separate bound for one process.
    assert_eq!(target(Some(1_024), Some(524_288), None), Some(CEILING));
    assert_eq!(target(Some(1_024), Some(1_048_576), None), Some(CEILING));
}

#[test]
fn a_hard_limit_below_the_ceiling_is_the_most_asked_for() {
    assert_eq!(target(Some(1_024), Some(4_096), None), Some(4_096));
    assert_eq!(target(Some(256), Some(4_096), Some(138_240)), Some(4_096));
}

#[test]
fn a_limit_is_never_lowered() {
    // Already at or above what would be asked for, or no limit at all.
    assert_eq!(target(Some(CEILING), Some(1_048_576), None), None);
    assert_eq!(target(Some(65_536), Some(1_048_576), None), None);
    assert_eq!(target(Some(1_048_576), None, None), None);
    assert_eq!(target(None, None, None), None);
    assert_eq!(target(None, None, Some(138_240)), None);
    // Nothing to gain: the soft limit is already the hard one, or the
    // system's bound for one process.
    assert_eq!(target(Some(1_024), Some(1_024), None), None);
    assert_eq!(target(Some(10_240), None, Some(10_240)), None);
}

/// On this machine, in a process of its own (the limit is the process's, and
/// the tests beside this one share theirs): from a soft limit as low as a
/// launcher's, `raise` ends at the limit `target` computes, leaves the hard
/// limit alone, and a second call changes nothing.
#[cfg(unix)]
#[test]
fn raise_lifts_a_low_limit_as_far_as_target_says() {
    use rustix::process::{Resource, Rlimit, setrlimit};

    use crate::open_files::{limits, per_process, raise};

    const CASE: &str = "RIVER_PILOT_TEST_OPEN_FILES_CASE";
    const LOW: u64 = 256;
    if std::env::var_os(CASE).is_none() {
        let mut command = std::process::Command::new(std::env::current_exe().unwrap());
        river_pilot_harness::fixture::without_profile(&mut command);
        let output = command
            .args([
                "open_files_tests::raise_lifts_a_low_limit_as_far_as_target_says",
                "--exact",
                "--nocapture",
            ])
            .env(CASE, "1")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        return;
    }
    let (_, hard) = limits().expect("this machine says what its limits are");
    let Some(expected) = target(Some(LOW), hard, per_process()) else {
        // A machine whose hard limit leaves no room above `LOW`: nothing to
        // raise here, and the cases above cover what `target` answers.
        return;
    };
    let low = Rlimit {
        current: Some(LOW),
        maximum: hard,
    };
    if let Err(error) = setrlimit(Resource::Nofile, low) {
        // A sandbox that lets no process change its limits: `raise` could
        // do nothing here either.
        eprintln!("not run, this machine refuses a change of limit: {error}");
        return;
    }
    raise();
    assert_eq!(limits().unwrap(), (Some(expected), hard), "from {LOW}");
    assert!(expected > LOW, "{expected}");
    raise();
    assert_eq!(limits().unwrap(), (Some(expected), hard));
}

/// A system that will not say what the limits are (a sandbox may refuse the
/// read): nothing is asked of it, and the limits stay as they were.
#[cfg(unix)]
#[test]
fn a_refused_read_leaves_the_limit_alone() {
    use crate::open_files::{limits, raise_from};

    let was = limits().expect("this machine says what its limits are");
    raise_from(Err(std::io::Error::from_raw_os_error(libc::EPERM)));
    assert_eq!(limits().unwrap(), was);
}

/// The system's own value for "no limit" is read as none, and a number as
/// itself.
#[cfg(unix)]
#[test]
fn no_limit_is_read_as_none() {
    use crate::open_files::finite;

    assert_eq!(finite(libc::RLIM_INFINITY), None);
    assert_eq!(finite(256), Some(256));
    assert_eq!(finite(0), Some(0));
}
