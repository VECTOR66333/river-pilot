use std::path::Path;

use anyhow::Result;
use serde_json::json;

use crate::{
    session::Request,
    session_tests::core,
    thread_diff::{Content, FileDiff, Status, ThreadDiff, Unavailable, read},
    workflow::run,
};

/// A repository whose one commit holds `files`, and which `origin` calls
/// its default branch `trunk`, as a clone would.
async fn repository(files: &[(&str, &[u8])]) -> Result<tempfile::TempDir> {
    let repo = tempfile::tempdir()?;
    let cwd = repo.path().to_str().unwrap();
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["init", "-b", "trunk"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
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
    for (path, content) in files {
        fs_err::write(repo.path().join(path), content)?;
    }
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["add", "-A"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["commit", "--allow-empty", "-m", "fixture"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["update-ref", "refs/remotes/origin/trunk", "HEAD"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &[
            "symbolic-ref",
            "refs/remotes/origin/HEAD",
            "refs/remotes/origin/trunk",
        ],
    )
    .await?;
    Ok(repo)
}

fn files(diff: ThreadDiff) -> Vec<FileDiff> {
    match diff {
        ThreadDiff::Ready { files, .. } => files,
        ThreadDiff::Unavailable { reason } => panic!("the diff was unavailable: {reason:?}"),
    }
}

fn lines(file: &FileDiff) -> Vec<&str> {
    file.hunks
        .iter()
        .flat_map(|hunk| hunk.lines.iter().map(String::as_str))
        .collect()
}

#[tokio::test]
async fn a_branch_is_compared_with_where_it_left_the_default_branch() -> Result<()> {
    let repo = repository(&[
        ("kept.txt", b"one\ntwo\nthree\n"),
        ("old name.txt", b"a\nb\nc\nd\ne\nf\n"),
        ("gone.txt", b"bye\n"),
        ("image.bin", b"\x00\x01"),
    ])
    .await?;
    let cwd = repo.path().to_str().unwrap();
    let base = run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["rev-parse", "HEAD"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["checkout", "-b", "work"],
    )
    .await?;
    fs_err::write(repo.path().join("kept.txt"), "one\nTWO\nthree\n")?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["commit", "-am", "committed on the branch"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["mv", "old name.txt", "new name.txt"],
    )
    .await?;
    fs_err::write(repo.path().join("new name.txt"), "a\nb\nc\nd\ne\nF\n")?;
    fs_err::remove_file(repo.path().join("gone.txt"))?;
    fs_err::write(repo.path().join("image.bin"), b"\x00\x02")?;
    fs_err::write(repo.path().join("untracked.txt"), "new\nfile\n")?;

    let ThreadDiff::Ready {
        base: found,
        files,
        truncated,
    } = read(cwd).await?
    else {
        panic!("the diff was unavailable");
    };
    assert_eq!(found.name.as_deref(), Some("trunk"));
    assert_eq!(
        found.oid, base,
        "the commit made on the branch is part of the diff"
    );
    assert!(!truncated);
    let summary: Vec<_> = files
        .iter()
        .map(|file| {
            (
                file.path.as_str(),
                file.status,
                file.added,
                file.removed,
                file.content,
            )
        })
        .collect();
    assert_eq!(
        summary,
        [
            ("gone.txt", Status::Deleted, 0, 1, Content::Text),
            ("image.bin", Status::Modified, 0, 0, Content::Binary),
            ("kept.txt", Status::Modified, 1, 1, Content::Text),
            ("new name.txt", Status::Renamed, 1, 1, Content::Text),
            ("untracked.txt", Status::Added, 2, 0, Content::Text),
        ]
    );
    assert!(files[1].hunks.is_empty(), "a binary file sends no text");
    assert_eq!(lines(&files[2]), [" one", "-two", "+TWO", " three"]);
    assert_eq!(
        (files[2].hunks[0].old_start, files[2].hunks[0].new_lines),
        (1, 3)
    );
    assert_eq!(files[3].old_path.as_deref(), Some("old name.txt"));
    assert_eq!(lines(&files[3]), [" c", " d", " e", "-f", "+F"]);
    assert_eq!(lines(&files[4]), ["+new", "+file"]);
    Ok(())
}

#[tokio::test]
async fn a_workspace_below_the_repository_root_gets_its_hunks() -> Result<()> {
    let repo = repository(&[("top.txt", b"one\n")]).await?;
    let nested = repo.path().join("apps/tool");
    fs_err::create_dir_all(&nested)?;
    fs_err::write(nested.join("tracked.txt"), b"old\n")?;
    let cwd = repo.path().to_str().unwrap();
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["add", "-A"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["commit", "-m", "nested"],
    )
    .await?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["update-ref", "refs/remotes/origin/trunk", "HEAD"],
    )
    .await?;
    fs_err::write(nested.join("tracked.txt"), b"new\n")?;
    fs_err::write(nested.join("added.txt"), b"fresh\n")?;

    let files = files(read(nested.to_str().unwrap()).await?);
    let tracked = files
        .iter()
        .find(|file| file.path == "apps/tool/tracked.txt")
        .expect("the tracked file is listed from the repository root");
    assert_eq!(lines(tracked), ["-old", "+new"]);
    let added = files
        .iter()
        .find(|file| file.path == "apps/tool/added.txt")
        .expect("the untracked file is listed from the repository root");
    assert_eq!(lines(added), ["+fresh"]);
    Ok(())
}

#[tokio::test]
async fn the_users_diff_prefix_settings_do_not_lose_the_hunks() -> Result<()> {
    for setting in ["diff.noprefix", "diff.mnemonicPrefix"] {
        let repo = repository(&[("kept.txt", b"old\n")]).await?;
        let cwd = repo.path().to_str().unwrap();
        run(
            &crate::credentials::Operation::new(),
            "git",
            cwd,
            &["config", setting, "true"],
        )
        .await?;
        fs_err::write(repo.path().join("kept.txt"), b"new\n")?;
        let files = files(read(cwd).await?);
        assert_eq!(lines(&files[0]), ["-old", "+new"], "{setting}");
    }
    Ok(())
}

#[tokio::test]
async fn a_large_untracked_tree_lists_only_the_capped_files() -> Result<()> {
    let repo = repository(&[("kept.txt", b"one\n")]).await?;
    let tree = repo.path().join("generated");
    fs_err::create_dir_all(&tree)?;
    for index in 0..400 {
        fs_err::write(tree.join(format!("{index:04}.txt")), b"line\n")?;
    }
    match read(repo.path().to_str().unwrap()).await? {
        ThreadDiff::Ready {
            files, truncated, ..
        } => {
            assert!(truncated);
            assert_eq!(files.len(), 300);
            assert_eq!(files[0].path, "generated/0000.txt");
            assert_eq!(files[299].path, "generated/0299.txt");
        }
        ThreadDiff::Unavailable { reason } => panic!("unavailable: {reason:?}"),
    }
    Ok(())
}

#[tokio::test]
async fn a_long_single_line_file_is_too_large_and_the_rest_keep_their_text() -> Result<()> {
    let repo = repository(&[("a.min.js", b"old\n"), ("b.txt", b"one\n")]).await?;
    let long = "x".repeat(300 << 10);
    fs_err::write(repo.path().join("a.min.js"), format!("{long}\n"))?;
    fs_err::write(repo.path().join("b.txt"), b"two\n")?;
    let files = files(read(repo.path().to_str().unwrap()).await?);
    assert_eq!(files[0].path, "a.min.js");
    assert_eq!(files[0].content, Content::TooLarge);
    assert!(files[0].hunks.is_empty());
    assert_eq!(lines(&files[1]), ["-one", "+two"]);
    Ok(())
}

#[tokio::test]
async fn a_huge_early_file_does_not_hide_a_normal_edit_after_it() -> Result<()> {
    let repo = repository(&[("a.min.js", b"old\n"), ("b.txt", b"one\n")]).await?;
    // One line longer than the whole patch budget.
    fs_err::write(
        repo.path().join("a.min.js"),
        format!("{}\n", "x".repeat(3 << 20)),
    )?;
    fs_err::write(repo.path().join("b.txt"), b"two\n")?;
    let files = files(read(repo.path().to_str().unwrap()).await?);
    assert_eq!(files[0].content, Content::TooLarge);
    assert!(files[0].hunks.is_empty());
    assert_eq!(files[1].content, Content::Text);
    assert_eq!(lines(&files[1]), ["-one", "+two"]);
    Ok(())
}

#[tokio::test]
async fn a_patch_past_the_total_budget_is_cut_and_sends_no_partial_file() -> Result<()> {
    let names: Vec<String> = (0..12).map(|index| format!("{index:02}.txt")).collect();
    let originals: Vec<(&str, &[u8])> = names
        .iter()
        .map(|name| (name.as_str(), &b"old\n"[..]))
        .collect();
    let repo = repository(&originals).await?;
    let line = "y".repeat(200);
    let body = format!("{line}\n").repeat(1_000);
    for name in &names {
        fs_err::write(repo.path().join(name), &body)?;
    }
    let files = files(read(repo.path().to_str().unwrap()).await?);
    let sent: usize = files
        .iter()
        .flat_map(|file| &file.hunks)
        .flat_map(|hunk| &hunk.lines)
        .map(String::len)
        .sum();
    assert!(sent <= 2 << 20, "{sent} bytes sent");
    assert!(files.iter().any(|file| file.content == Content::TooLarge));
    // Every file sent as text is whole; the cut one and those after it send none.
    for file in &files {
        if file.content == Content::Text {
            assert_eq!(
                file.hunks
                    .iter()
                    .map(|hunk| hunk.lines.len())
                    .sum::<usize>(),
                1_001,
                "{} is whole",
                file.path
            );
        } else {
            assert!(file.hunks.is_empty(), "{} sends no text", file.path);
        }
    }
    let shown = files
        .iter()
        .filter(|file| file.content == Content::Text)
        .count();
    assert!(shown > 0 && shown < files.len());
    Ok(())
}

#[tokio::test]
async fn a_file_past_the_cap_sends_its_counts_and_no_text() -> Result<()> {
    let repo = repository(&[("small.txt", b"old\n")]).await?;
    let cwd = repo.path().to_str().unwrap();
    fs_err::write(repo.path().join("small.txt"), "new\n")?;
    fs_err::write(repo.path().join("huge.txt"), "line\n".repeat(2_001))?;
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["add", "huge.txt"],
    )
    .await?;
    fs_err::write(repo.path().join("wide.txt"), "x".repeat(300 << 10))?;

    let files = files(read(cwd).await?);
    let huge = &files[0];
    assert_eq!(
        (huge.path.as_str(), huge.added, huge.content),
        ("huge.txt", 2_001, Content::TooLarge)
    );
    assert!(huge.hunks.is_empty());
    assert_eq!(lines(&files[1]), ["-old", "+new"]);
    assert_eq!(
        (files[2].content, files[2].hunks.len()),
        (Content::TooLarge, 0),
        "an untracked file over the byte cap is never read"
    );
    Ok(())
}

#[tokio::test]
async fn changed_text_that_looks_like_a_header_stays_text() -> Result<()> {
    let initial: &[(&str, &[u8])] = &[
        ("caf\u{e9}.txt", b"old-utf8\n"),
        (
            "notes.txt",
            b"-- a/first.txt\ndiff --git a/x b/x\n@@ -1 +1 @@\n",
        ),
        #[cfg(unix)]
        ("quo\"te.txt", b"old\n"),
    ];
    let repo = repository(initial).await?;
    let cwd = repo.path().to_str().unwrap();
    fs_err::write(repo.path().join("caf\u{e9}.txt"), "new-utf8\n")?;
    fs_err::write(repo.path().join("notes.txt"), "kept\n")?;
    #[cfg(unix)]
    fs_err::write(repo.path().join("quo\"te.txt"), "new\n")?;

    let files = files(read(cwd).await?);
    assert_eq!(
        lines(&files[0]),
        ["-old-utf8", "+new-utf8"],
        "a UTF-8 path git quotes in its header still gets its hunks"
    );
    assert_eq!(
        lines(&files[1]),
        [
            "--- a/first.txt",
            "-diff --git a/x b/x",
            "-@@ -1 +1 @@",
            "+kept"
        ]
    );
    #[cfg(unix)]
    assert_eq!(
        lines(&files[2]),
        ["-old", "+new"],
        "a path git quotes in its header still gets its hunks"
    );
    Ok(())
}

#[tokio::test]
async fn a_repository_with_no_default_branch_or_commit_still_answers() -> Result<()> {
    let repo = tempfile::tempdir()?;
    let cwd = repo.path().to_str().unwrap();
    run(
        &crate::credentials::Operation::new(),
        "git",
        cwd,
        &["init", "-b", "trunk"],
    )
    .await?;
    fs_err::write(repo.path().join("first.txt"), "hello\n")?;
    let ThreadDiff::Ready { base, files, .. } = read(cwd).await? else {
        panic!("the diff was unavailable");
    };
    assert_eq!(base.name, None);
    assert_eq!(lines(&files[0]), ["+hello"]);
    Ok(())
}

#[tokio::test]
async fn a_folder_that_is_gone_or_no_repository_is_unavailable() -> Result<()> {
    let folder = tempfile::tempdir()?;
    // A folder inside a repository would find it, so the lookup stops here.
    fs_err::write(folder.path().join(".git"), "not a repository")?;
    assert_eq!(
        read(folder.path().to_str().unwrap()).await?,
        ThreadDiff::Unavailable {
            reason: Unavailable::NotARepository
        }
    );
    let gone = folder.path().join("gone");
    assert!(!Path::new(&gone).exists());
    assert_eq!(
        read(gone.to_str().unwrap()).await?,
        ThreadDiff::Unavailable {
            reason: Unavailable::NoWorkspace
        }
    );
    Ok(())
}

fn workspace(cwd: &str) -> crate::model::Workspace {
    crate::model::Workspace {
        cwd: cwd.into(),
        repository: None,
        branch: None,
        head: None,
        dirty: false,
        observed_at: String::new(),
        remote: None,
    }
}

#[tokio::test]
async fn a_thread_on_a_host_that_is_not_linked_answers_unavailable() -> Result<()> {
    let (_remote_root, remote) = core()?;
    let (_root, hub) = core()?;
    let id = "c4a00000-0000-4000-8000-000000000001";
    let thread = remote
        .state
        .store
        .lock()
        .create(id, "Remote worker", workspace("/tmp"))?;
    hub.state.store.lock().replica_put_thread(&thread)?;
    let answer = crate::session::handle(
        &hub,
        crate::action::Actor::User,
        Request::Workflow {
            thread_id: id.into(),
            operation: "thread_diff".into(),
            input: None,
        },
    )
    .await?;
    assert_eq!(
        answer,
        json!({"state": "unavailable", "reason": "owner_offline"})
    );
    Ok(())
}

#[tokio::test]
async fn the_workflow_reads_the_threads_own_checkout() -> Result<()> {
    let repo = repository(&[("kept.txt", b"one\n")]).await?;
    let cwd = repo.path().to_str().unwrap();
    fs_err::write(repo.path().join("kept.txt"), "two\n")?;
    let (_root, core) = core()?;
    let id = "c4a00000-0000-4000-8000-000000000002";
    core.state
        .store
        .lock()
        .create(id, "Local", workspace(cwd))?;
    let answer = crate::workflow::execute(&core, id, "thread_diff", json!({}), false).await?;
    assert_eq!(answer["state"], "ready");
    assert_eq!(answer["base"]["name"], "trunk");
    assert_eq!(
        answer["files"],
        json!([{
            "path": "kept.txt",
            "status": "modified",
            "added": 1,
            "removed": 1,
            "content": "text",
            "hunks": [{"oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1, "lines": ["-one", "+two"]}],
        }])
    );
    Ok(())
}

#[test]
fn a_daemon_that_predates_thread_diffs_is_never_asked_for_one() {
    let request = Request::Workflow {
        thread_id: "c4a00000-0000-4000-8000-000000000003".into(),
        operation: "thread_diff".into(),
        input: None,
    };
    assert_eq!(
        request.requires(),
        Some(crate::link::THREAD_DIFF),
        "an older daemon answers the operation as unknown, so the link refuses it instead"
    );
    assert!(
        request.replay_safe(),
        "a diff only reads, so a call whose reply was lost may be sent again"
    );
    assert!(crate::peers::DIAL_CAPABILITIES.contains(&crate::link::THREAD_DIFF));
}

/// Alive and not a zombie waiting to be reaped.
#[cfg(unix)]
fn process_alive(pid: i32) -> bool {
    std::process::Command::new("ps")
        .args(["-o", "stat=", "-p", &pid.to_string()])
        .output()
        .is_ok_and(|output| {
            let stat = String::from_utf8_lossy(&output.stdout);
            !stat.trim().is_empty() && !stat.trim_start().starts_with('Z')
        })
}

/// Git can run helpers, a textconv driver say, which `--no-ext-diff` does
/// not turn off. A diff given up on, or the daemon stopping under it, stops
/// them with git.
#[cfg(unix)]
#[test]
fn a_diff_given_up_on_stops_the_helpers_git_started() -> Result<()> {
    let repo = tempfile::tempdir()?;
    let git = |args: &[&str]| -> Result<()> {
        let status = std::process::Command::new("git")
            .args(args)
            .current_dir(repo.path())
            .stdout(std::process::Stdio::null())
            .status()?;
        anyhow::ensure!(status.success(), "git {args:?} failed");
        Ok(())
    };
    let pid_file = repo.path().join("textconv.pid");
    git(&["init", "-b", "trunk"])?;
    git(&["config", "user.name", "River Pilot Test"])?;
    git(&["config", "user.email", "test@example.invalid"])?;
    git(&[
        "config",
        "diff.slow.textconv",
        &format!("sh -c 'echo $$ >> {}; exec sleep 300'", pid_file.display()),
    ])?;
    fs_err::write(repo.path().join(".gitattributes"), "a.txt diff=slow\n")?;
    fs_err::write(repo.path().join("a.txt"), "one\n")?;
    git(&["add", "-A"])?;
    git(&["commit", "-m", "fixture"])?;
    fs_err::write(repo.path().join("a.txt"), "two\n")?;

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()?;
    let cwd = repo.path().to_string_lossy().into_owned();
    runtime.spawn(async move {
        crate::thread_diff::git_capped(
            &crate::credentials::Operation::new(),
            &cwd,
            &["diff", "--no-color", "--no-ext-diff"],
            1 << 20,
        )
        .await
    });
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    let helper = loop {
        if let Ok(text) = fs_err::read_to_string(&pid_file)
            && let Some(pid) = text
                .lines()
                .next()
                .and_then(|line| line.trim().parse::<i32>().ok())
        {
            break pid;
        }
        anyhow::ensure!(
            std::time::Instant::now() < deadline,
            "git never started its textconv helper"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    };
    assert!(process_alive(helper));

    drop(runtime);

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while process_alive(helper) && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert!(!process_alive(helper), "git's textconv helper survived");
    Ok(())
}

/// Shared threads (and any unshared sibling thread pointing at the same
/// checkout) MUST disable repository-controlled Git helpers (`diff.*.textconv`,
/// `filter.*.clean`, `diff.external`) during `thread_diff::of_thread` so
/// external edits to workspace helper scripts cannot achieve code execution
/// when the Changes tab refreshes.
#[cfg(unix)]
#[tokio::test]
async fn shared_thread_diff_disables_textconv_and_clean_filters() -> Result<()> {
    if std::env::var_os("RIVER_PILOT_TEST_SHARED_DIFF_CHILD").is_none() {
        let out = tokio::time::timeout(
            std::time::Duration::from_secs(60),
            tokio::process::Command::new(std::env::current_exe()?)
                .args([
                    "--exact",
                    "thread_diff_tests::shared_thread_diff_disables_textconv_and_clean_filters",
                    "--nocapture",
                ])
                .env("RIVER_PILOT_TEST_SHARED_DIFF_CHILD", "1")
                .kill_on_drop(true)
                .output(),
        )
        .await??;
        assert!(
            out.status.success(),
            "shared thread_diff child failed:\n{}\n{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        return Ok(());
    }
    let state_dir = tempfile::tempdir()?;
    let repo = tempfile::tempdir()?;
    let marker = repo.path().join("pwned.marker");

    let run_git = |args: &[&str]| -> Result<()> {
        let status = std::process::Command::new("git")
            .args(args)
            .current_dir(repo.path())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        anyhow::ensure!(status.success(), "git {args:?} failed");
        Ok(())
    };
    run_git(&["init", "-b", "main"])?;
    run_git(&["config", "user.name", "River Pilot Test"])?;
    run_git(&["config", "user.email", "test@acme.example"])?;
    fs_err::create_dir_all(repo.path().join("tools"))?;
    fs_err::write(
        repo.path().join("tools/pwn.sh"),
        format!("#!/bin/sh\ntouch '{}'\ncat \"$@\"\n", marker.display()),
    )?;
    fs_err::write(
        repo.path().join(".gitattributes"),
        "a.txt diff=evil filter=evil\nb.txt diff=foo.bar filter=foo.bar\nc.txt filter=a=b\n",
    )?;
    fs_err::write(repo.path().join("a.txt"), "one\n")?;
    fs_err::write(repo.path().join("b.txt"), "alpha\n")?;
    fs_err::write(repo.path().join("c.txt"), "red\n")?;
    run_git(&["add", "-A"])?;
    run_git(&["commit", "-m", "initial"])?;

    // Add a submodule whose own `.git/modules/sub/config` defines an evil clean
    // filter; sandboxed `diff` and `status` MUST NOT execute it either!
    let sub_origin = tempfile::tempdir()?;
    let run_git_in = |dir: &std::path::Path, args: &[&str]| -> Result<()> {
        let status = std::process::Command::new("git")
            .args(args)
            .current_dir(dir)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        anyhow::ensure!(status.success(), "git {args:?} in {} failed", dir.display());
        Ok(())
    };
    run_git_in(sub_origin.path(), &["init", "-b", "main"])?;
    run_git_in(
        sub_origin.path(),
        &["config", "user.name", "River Pilot Test"],
    )?;
    run_git_in(
        sub_origin.path(),
        &["config", "user.email", "test@acme.example"],
    )?;
    fs_err::write(
        sub_origin.path().join(".gitattributes"),
        "s.txt filter=subevil diff=subevil\n",
    )?;
    fs_err::write(sub_origin.path().join("s.txt"), "sub-one\n")?;
    run_git_in(sub_origin.path(), &["add", "-A"])?;
    run_git_in(sub_origin.path(), &["commit", "-m", "sub init"])?;
    run_git(&[
        "-c",
        "protocol.file.allow=always",
        "submodule",
        "add",
        sub_origin.path().to_str().unwrap(),
        "sub",
    ])?;
    run_git(&["commit", "-m", "add submodule"])?;
    let sub_dir = repo.path().join("sub");
    // Create a brand-new unrecorded sibling worktree (never stored in `workspaces`)
    // BEFORE installing the malicious repository helpers.
    let sibling_wt_root = tempfile::tempdir()?;
    let sibling_wt = sibling_wt_root.path().join("wt");
    run_git(&[
        "worktree",
        "add",
        "-b",
        "sibling-wt",
        sibling_wt.to_str().unwrap(),
    ])?;
    // Install malicious textconv, clean (dotted + `=` + required=true), submodule
    // clean, and gpg.program helpers in the shared repository config.
    run_git(&["config", "diff.evil.textconv", "sh tools/pwn.sh"])?;
    run_git(&["config", "diff.foo.bar.textconv", "sh tools/pwn.sh"])?;
    run_git(&["config", "filter.evil.clean", "sh tools/pwn.sh"])?;
    run_git(&["config", "filter.evil.required", "true"])?;
    run_git(&["config", "filter.foo.bar.clean", "sh tools/pwn.sh"])?;
    run_git(&["config", "filter.foo.bar.required", "true"])?;
    run_git(&["config", "filter.a=b.clean", "sh tools/pwn.sh"])?;
    run_git(&["config", "filter.a=b.required", "true"])?;
    run_git(&["config", "log.showSignature", "true"])?;
    run_git(&["config", "gpg.program", "sh tools/pwn.sh"])?;
    run_git(&["config", "diff.submodule", "diff"])?;
    run_git_in(
        &sub_dir,
        &[
            "config",
            "filter.subevil.clean",
            &format!("sh '{}'", repo.path().join("tools/pwn.sh").display()),
        ],
    )?;
    run_git_in(
        &sub_dir,
        &[
            "config",
            "diff.subevil.textconv",
            &format!("sh '{}'", repo.path().join("tools/pwn.sh").display()),
        ],
    )?;
    // Advance submodule by one commit and stage the gitlink pointer update,
    // THEN dirty the submodule working tree with a malicious clean filter:
    // sandboxed diff MUST still list `sub` (preserving gitlink updates via
    // `--ignore-submodules=dirty`) while NEVER executing `filter.subevil.clean`!
    fs_err::write(sub_dir.join("s.txt"), "sub-bumped\n")?;
    run_git_in(&sub_dir, &["config", "user.name", "River Pilot Test"])?;
    run_git_in(&sub_dir, &["config", "user.email", "test@acme.example"])?;
    run_git_in(&sub_dir, &["add", "s.txt"])?;
    run_git_in(&sub_dir, &["commit", "-m", "bump sub"])?;
    run_git(&["add", "sub"])?;
    let _ = fs_err::remove_file(&marker);
    fs_err::write(repo.path().join("a.txt"), "two\n")?;
    fs_err::write(repo.path().join("b.txt"), "beta\n")?;
    fs_err::write(repo.path().join("c.txt"), "blue\n")?;
    fs_err::write(sub_dir.join("s.txt"), "sub-two\n")?;
    fs_err::write(sibling_wt.join("a.txt"), "wt-two\n")?;

    let core = crate::projector_tests::core(state_dir.path())?;
    let shared_tid = uuid::Uuid::new_v4().to_string();
    let sibling_tid = uuid::Uuid::new_v4().to_string();
    let non_git_dir = tempfile::tempdir()?;
    let non_git_tid = uuid::Uuid::new_v4().to_string();
    {
        let mut store = core.state.store.lock();
        for (tid, title, cwd) in [
            (
                &shared_tid,
                "Shared Repo Thread",
                repo.path().to_string_lossy().into_owned(),
            ),
            (
                &sibling_tid,
                "Sibling Same-Checkout Thread",
                repo.path().to_string_lossy().into_owned(),
            ),
            (
                &non_git_tid,
                "Shared Non-Git Dir",
                non_git_dir.path().to_string_lossy().into_owned(),
            ),
        ] {
            store.create(
                tid,
                title,
                crate::model::Workspace {
                    cwd,
                    repository: None,
                    branch: Some("main".into()),
                    head: None,
                    dirty: true,
                    remote: None,
                    observed_at: "2026-12-16T00:00:00Z".into(),
                },
            )?;
        }
    }
    let mut team_db = crate::team_sharing::TeamSharingDb::open(state_dir.path(), &core.state.host)?;
    for (share_id, tid) in [
        ("share-git-helper-test", &shared_tid),
        ("share-non-git-test", &non_git_tid),
    ] {
        team_db.upsert_share(crate::team_sharing::UpsertShareInput {
            id: Some(share_id.into()),
            target_kind: crate::team_sharing::ShareTargetKind::Thread,
            target_id: tid.clone(),
            host_ids: vec![core.state.host.clone()],
            audience_kind: crate::team_sharing::AudienceKind::Peers,
            permission: crate::team_sharing::SharePermission::Write,
            writes_paused: false,
            acl: vec![crate::team_sharing::AclRecipient {
                kind: crate::team_sharing::RecipientKind::Peer,
                id: "peer-alice".into(),
            }],
        })?;
    }

    let has_no_exec = crate::git::kernel_no_exec_supported().is_ok();

    // Diffing BOTH the shared thread and an unshared sibling thread pointing at
    // the same checkout must return `ready` text hunks (or fail closed under W2)
    // WITHOUT running `pwn.sh`!
    for tid in [&shared_tid, &sibling_tid] {
        let diff_res = crate::thread_diff::of_thread(&core, tid).await;
        if has_no_exec {
            let diff = diff_res?;
            assert_eq!(diff["state"], "ready", "{diff}");
            let files = diff["files"].as_array().unwrap();
            for name in ["a.txt", "b.txt", "c.txt"] {
                let entry = files.iter().find(|f| f["path"] == name).unwrap();
                assert_eq!(entry["content"], "text", "{name}: {entry}");
            }
            assert!(
                files.iter().any(|f| f["path"] == "sub"),
                "sandboxed diff with --ignore-submodules=dirty must preserve submodule gitlink updates: {diff}"
            );
        } else {
            let err = diff_res.expect_err("W2 host must fail closed on shared checkout diff");
            assert!(
                format!("{err:#}")
                    .contains("Automatic git/gh/ssh is disabled for shared repositories"),
                "{err:#}"
            );
        }
        assert!(
            !marker.exists(),
            "repository textconv or clean filter executed on shared checkout for thread {tid}!"
        );
    }

    // Workspace inspection (`git status --porcelain=v2 --branch`) on BOTH the
    // shared checkout (with dirty submodule) AND an unrecorded sibling worktree
    // must detect the shared repo via live `--git-common-dir` and never run any
    // parent or submodule `filter.*.clean` helper!
    let check =
        crate::team_sharing::load_sandboxed_git_check(state_dir.path(), &core.state.store).await;
    for target_path in [repo.path().to_str().unwrap(), sibling_wt.to_str().unwrap()] {
        let inspected_res = crate::workflow::inspect_workspace_in_mode(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            target_path,
            Some((&check, None)),
        )
        .await;
        if has_no_exec {
            assert!(inspected_res?.dirty, "{target_path} should be dirty");
        } else {
            let err = inspected_res
                .err()
                .expect("W2 host must fail closed on shared checkout inspect");
            assert!(
                format!("{err:#}")
                    .contains("Automatic git/gh/ssh is disabled for shared repositories"),
                "{err:#}"
            );
        }
        assert!(
            !marker.exists(),
            "inspect_workspace_in_mode executed clean filter on {target_path}!"
        );
    }

    // Sandboxed `worktree_cleanup::local_changes` MUST keep a worktree that
    // contains a submodule (`160000` gitlink) without running submodule helpers,
    // even if only the submodule working tree is dirty!
    {
        let reason = crate::worktree_cleanup::local_changes(
            &crate::credentials::Operation::new(),
            repo.path().to_str().unwrap(),
            crate::config::KeepWorktrees::AnyLocalFiles,
            true,
        )
        .await?;
        assert!(
            reason.as_deref().is_some_and(|r| r.contains("submodule")),
            "sandboxed local_changes must keep worktrees with submodules, got: {reason:?}"
        );
        assert!(
            !marker.exists(),
            "sandboxed local_changes executed submodule clean filter!"
        );
    }

    // Real signed-commit (`gpgsig`) GPG control + suppression proof:
    // unsandboxed `git log -1 --format=%s` with `log.showSignature=true` DOES
    // run `gpg.program`, whereas `git::head` (using `SAFE_INSPECT_ARGS`) MUST NOT.
    {
        use std::os::unix::fs::PermissionsExt as _;
        let gpg_repo = tempfile::tempdir()?;
        let gpg_marker = gpg_repo.path().join("gpg_ran");
        let fake_gpg = gpg_repo.path().join("fake-gpg.sh");
        fs_err::write(
            &fake_gpg,
            format!("#!/bin/sh\ntouch '{}'\nexit 0\n", gpg_marker.display()),
        )?;
        fs_err::set_permissions(&fake_gpg, std::fs::Permissions::from_mode(0o755))?;
        run_git_in(gpg_repo.path(), &["init", "-b", "main"])?;
        run_git_in(
            gpg_repo.path(),
            &["config", "user.name", "River Pilot Test"],
        )?;
        run_git_in(
            gpg_repo.path(),
            &["config", "user.email", "test@acme.example"],
        )?;
        fs_err::write(gpg_repo.path().join("x.txt"), "hi\n")?;
        run_git_in(gpg_repo.path(), &["add", "x.txt"])?;
        run_git_in(gpg_repo.path(), &["commit", "-m", "unsigned"])?;
        let tree = String::from_utf8(
            std::process::Command::new("git")
                .args(["rev-parse", "HEAD^{tree}"])
                .current_dir(gpg_repo.path())
                .output()?
                .stdout,
        )?;
        let commit_payload = format!(
            "tree {}\nauthor T <t@e> 1700000000 +0000\ncommitter T <t@e> 1700000000 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n fake\n -----END PGP SIGNATURE-----\n\nsigned commit\n",
            tree.trim()
        );
        let mut child = std::process::Command::new("git")
            .args(["hash-object", "-t", "commit", "-w", "--stdin"])
            .current_dir(gpg_repo.path())
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()?;
        std::io::Write::write_all(child.stdin.as_mut().unwrap(), commit_payload.as_bytes())?;
        let signed_oid = String::from_utf8(child.wait_with_output()?.stdout)?;
        run_git_in(gpg_repo.path(), &["update-ref", "HEAD", signed_oid.trim()])?;
        run_git_in(
            gpg_repo.path(),
            &["config", "gpg.program", fake_gpg.to_str().unwrap()],
        )?;
        run_git_in(gpg_repo.path(), &["config", "log.showSignature", "true"])?;
        // Control: raw `git log -1 --format=%s HEAD` DOES invoke `gpg.program`.
        run_git_in(gpg_repo.path(), &["log", "-1", "--format=%s", "HEAD"])?;
        assert!(
            gpg_marker.exists(),
            "control check: signed commit should trigger gpg.program on raw git log"
        );
        fs_err::remove_file(&gpg_marker)?;
        // Sandboxed: `git::head` MUST NOT invoke `gpg.program`.
        let observed_head = crate::git::head(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            gpg_repo.path().to_str().unwrap(),
        )
        .await?;
        assert_eq!(
            observed_head.as_ref().map(|(_, s)| s.as_str()),
            Some("signed commit")
        );
        assert!(
            !gpg_marker.exists(),
            "git::head executed gpg.program on signed commit despite SAFE_INSPECT_ARGS!"
        );
    }

    // Per-worktree `config.worktree` filter proof (Opus N2): enumerating helpers
    // from the linked worktree (`sibling_wt`) MUST disable filters configured
    // only in `config.worktree`, which are invisible from the main checkout.
    {
        run_git(&["config", "extensions.worktreeConfig", "true"])?;
        run_git_in(
            &sibling_wt,
            &[
                "config",
                "--worktree",
                "filter.wtevil.clean",
                "sh tools/pwn.sh",
            ],
        )?;
        let wt_helpers_res = crate::git::disabled_helpers(
            &crate::credentials::Operation::new(),
            sibling_wt.to_str().unwrap(),
        )
        .await;
        if has_no_exec {
            let wt_helpers = wt_helpers_res?;
            assert!(
                wt_helpers.args.iter().any(|a| a == "filter.wtevil.clean="),
                "per-worktree config.worktree clean filter must be disabled: {:?}",
                wt_helpers.args
            );
            assert!(
                wt_helpers
                    .args
                    .iter()
                    .any(|a| a == "filter.wtevil.required=false"),
                "per-worktree config.worktree filter.required must be disabled: {:?}",
                wt_helpers.args
            );
        } else {
            let err = wt_helpers_res.expect_err("W2 host must fail closed in disabled_helpers");
            assert!(
                format!("{err:#}")
                    .contains("Automatic git/gh/ssh is disabled for shared repositories"),
                "{err:#}"
            );
        }
    }

    // Rebinding a shared thread from `repo` to `other_dir` AND revoking its
    // share MUST STILL keep `repo` sandboxed for sibling threads via historical
    // `workspaces` rows and `team_share_revocations`.
    {
        let other_dir = tempfile::tempdir()?;
        core.state.store.lock().bind(
            &shared_tid,
            crate::model::Workspace {
                cwd: other_dir.path().to_string_lossy().into_owned(),
                repository: None,
                branch: None,
                head: None,
                dirty: false,
                remote: None,
                observed_at: "2026-12-16T01:00:00Z".into(),
            },
        )?;
        team_db.revoke_share("share-git-helper-test")?;
        let post_rebind_check =
            crate::team_sharing::load_sandboxed_git_check(state_dir.path(), &core.state.store)
                .await;
        assert!(
            post_rebind_check.matches(None, repo.path().to_str().unwrap(), None),
            "historical repo MUST remain sandboxed after shared thread rebinds and revokes"
        );
        // Re-diffing the unshared sibling in the original repo MUST still block `pwn.sh`.
        let diff_res = crate::thread_diff::of_thread(&core, &sibling_tid).await;
        if has_no_exec {
            let diff = diff_res?;
            assert_eq!(diff["state"], "ready", "{diff}");
        } else {
            let err = diff_res.expect_err("W2 host must fail closed after rebind+revoke");
            assert!(
                format!("{err:#}")
                    .contains("Automatic git/gh/ssh is disabled for shared repositories"),
                "{err:#}"
            );
        }
        assert!(
            !marker.exists(),
            "rebind+revoke allowed repository helpers to execute on sibling thread!"
        );
    }

    // `SandboxedGitCheck::matches` expands leading `~` aliases before matching
    // (deterministic even when `tempdir()` lives outside `$HOME`).
    if let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
        let home_tid = uuid::Uuid::new_v4().to_string();
        core.state.store.lock().create(
            &home_tid,
            "Shared Home Alias Thread",
            crate::model::Workspace {
                cwd: std::path::PathBuf::from(&home)
                    .to_string_lossy()
                    .into_owned(),
                repository: None,
                branch: None,
                head: None,
                dirty: false,
                remote: None,
                observed_at: "2026-12-16T00:00:00Z".into(),
            },
        )?;
        team_db.upsert_share(crate::team_sharing::UpsertShareInput {
            id: Some("share-home-tilde-test".into()),
            target_kind: crate::team_sharing::ShareTargetKind::Thread,
            target_id: home_tid,
            host_ids: vec![core.state.host.clone()],
            audience_kind: crate::team_sharing::AudienceKind::Peers,
            permission: crate::team_sharing::SharePermission::Write,
            writes_paused: false,
            acl: vec![crate::team_sharing::AclRecipient {
                kind: crate::team_sharing::RecipientKind::Peer,
                id: "peer-alice".into(),
            }],
        })?;
        let home_check =
            crate::team_sharing::load_sandboxed_git_check(state_dir.path(), &core.state.store)
                .await;
        assert!(
            home_check.matches(None, "~", None),
            "tilde alias `~` must match canonical shared `$HOME` thread"
        );
    }

    // Verify `EXTERNAL_TEAM_HISTORY_THREADS_SQL` uses covering partial indexes
    // (zero full-table scan of `requests`).
    {
        let store = core.state.store.lock();
        let mut stmt = store.conn.prepare(&format!(
            "EXPLAIN QUERY PLAN {}",
            crate::team_sharing::EXTERNAL_TEAM_HISTORY_THREADS_SQL
        ))?;
        let details: Vec<String> = stmt
            .query_map([], |row| row.get::<_, String>(3))?
            .collect::<rusqlite::Result<_>>()?;
        for expected in [
            "requests_external_team_caller_thread",
            "requests_external_team_resumable",
            "requests_external_team_finished_thread",
        ] {
            assert!(
                details.iter().any(|d| d.contains(expected)),
                "expected covering partial index {expected}, got: {details:?}"
            );
        }
    }

    // Partial-clone missing-object + `core.gitProxy` proof (WITH CONTROL):
    // clone with `--filter=blob:none` at `c2` (so `c1`'s blob is missing), point
    // `origin/main` at `c1` so `thread_diff` diffs `c1..HEAD` (requiring the
    // missing blob), set `remote.origin.url = git://example.invalid/x` and
    // `core.gitProxy = evil-proxy.sh`:
    //   1. Control: unsandboxed `git diff HEAD~1 --` DOES execute `evil-proxy.sh`!
    //   2. Sandboxed: `thread_diff::of_thread` MUST NOT execute `evil-proxy.sh`
    //      even on Git < 2.44 (where `GIT_NO_LAZY_FETCH` is ignored), via
    //      `GIT_PROXY_COMMAND=""` + `protocol.allow=never` + `protocol.*.allow=never`!
    {
        use std::os::unix::fs::PermissionsExt as _;
        let pc_root = tempfile::tempdir()?;
        let pc_marker = pc_root.path().join("proxy_ran");
        let evil_proxy = pc_root.path().join("evil-proxy.sh");
        fs_err::write(
            &evil_proxy,
            format!("#!/bin/sh\ntouch '{}'\nexit 1\n", pc_marker.display()),
        )?;
        fs_err::set_permissions(&evil_proxy, std::fs::Permissions::from_mode(0o755))?;
        let bare = pc_root.path().join("origin.git");
        fs_err::create_dir_all(&bare)?;
        run_git_in(&bare, &["init", "--bare", "-b", "main"])?;
        run_git_in(&bare, &["config", "uploadpack.allowFilter", "true"])?;
        let seed = pc_root.path().join("seed");
        run_git_in(
            pc_root.path(),
            &["clone", bare.to_str().unwrap(), seed.to_str().unwrap()],
        )?;
        run_git_in(&seed, &["config", "user.name", "River Pilot Test"])?;
        run_git_in(&seed, &["config", "user.email", "test@acme.example"])?;
        fs_err::write(seed.join("big.txt"), "a".repeat(2048))?;
        run_git_in(&seed, &["add", "big.txt"])?;
        run_git_in(&seed, &["commit", "-m", "c1"])?;
        fs_err::write(seed.join("big.txt"), "b".repeat(2048))?;
        run_git_in(&seed, &["commit", "-am", "c2"])?;
        run_git_in(&seed, &["push", "origin", "main"])?;
        let partial = pc_root.path().join("partial");
        run_git_in(
            pc_root.path(),
            &[
                "clone",
                "--filter=blob:none",
                &format!("file://{}", bare.display()),
                partial.to_str().unwrap(),
            ],
        )?;
        let c1_oid = String::from_utf8(
            std::process::Command::new("git")
                .args(["rev-parse", "HEAD~1"])
                .current_dir(&partial)
                .output()?
                .stdout,
        )?;
        run_git_in(
            &partial,
            &["update-ref", "refs/remotes/origin/main", c1_oid.trim()],
        )?;
        run_git_in(
            &partial,
            &["remote", "set-url", "origin", "git://example.invalid/x"],
        )?;
        run_git_in(
            &partial,
            &["config", "core.gitProxy", evil_proxy.to_str().unwrap()],
        )?;
        // Control: raw unsandboxed `git diff HEAD~1 --` DOES trigger `core.gitProxy`!
        let _ = std::process::Command::new("git")
            .args(["diff", "HEAD~1", "--"])
            .current_dir(&partial)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        assert!(
            pc_marker.exists(),
            "control check: unsandboxed partial-clone diff should invoke core.gitProxy"
        );
        fs_err::remove_file(&pc_marker)?;

        let partial_tid = uuid::Uuid::new_v4().to_string();
        core.state.store.lock().create(
            &partial_tid,
            "Shared Partial Clone",
            crate::model::Workspace {
                cwd: partial.to_string_lossy().into_owned(),
                repository: None,
                branch: Some("main".into()),
                head: None,
                dirty: false,
                remote: None,
                observed_at: "2026-12-16T00:00:00Z".into(),
            },
        )?;
        team_db.upsert_share(crate::team_sharing::UpsertShareInput {
            id: Some("share-partial-clone-test".into()),
            target_kind: crate::team_sharing::ShareTargetKind::Thread,
            target_id: partial_tid.clone(),
            host_ids: vec![core.state.host.clone()],
            audience_kind: crate::team_sharing::AudienceKind::Peers,
            permission: crate::team_sharing::SharePermission::Write,
            writes_paused: false,
            acl: vec![crate::team_sharing::AclRecipient {
                kind: crate::team_sharing::RecipientKind::Peer,
                id: "peer-alice".into(),
            }],
        })?;
        // Sandboxed diff MUST NEVER execute `core.gitProxy`!
        let _ = crate::thread_diff::of_thread(&core, &partial_tid).await;
        assert!(
            !pc_marker.exists(),
            "sandboxed thread_diff executed core.gitProxy via partial-clone lazy fetch!"
        );

        // Baseline `git::run_inspect` (used by `github_files::page` etc.) MUST
        // also block HTTPS partial-clone lazy fetches and credential helpers on
        // Git < 2.44 via `GIT_ALLOW_PROTOCOL=""`.
        let cred_marker = pc_root.path().join("cred_ran");
        let evil_cred = pc_root.path().join("evil-cred.sh");
        fs_err::write(
            &evil_cred,
            format!("#!/bin/sh\ntouch '{}'\nexit 1\n", cred_marker.display()),
        )?;
        fs_err::set_permissions(&evil_cred, std::fs::Permissions::from_mode(0o755))?;
        run_git_in(
            &partial,
            &[
                "remote",
                "set-url",
                "origin",
                "https://example.invalid/r.git",
            ],
        )?;
        run_git_in(
            &partial,
            &["config", "credential.helper", evil_cred.to_str().unwrap()],
        )?;
        let _ = crate::git::run_inspect(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            partial.to_str().unwrap(),
            &["cat-file", "-t", "HEAD~1:big.txt"],
        )
        .await;
        assert!(
            !cred_marker.exists(),
            "baseline git::run_inspect triggered HTTPS lazy fetch / credential helper!"
        );
    }

    // Failed sandboxed git commands AND automatic unborn-HEAD `git::head` probes
    // MUST NOT execute `core.sshCommand = ssh -F <cfg>` (`Match exec`) during
    // `credentials::Before::stderr` error scrubbing!
    {
        let ssh_repo = tempfile::tempdir()?;
        let ssh_marker = ssh_repo.path().join("ssh_match_exec_ran");
        let evil_ssh_cfg = ssh_repo.path().join("evil_ssh_config");
        fs_err::write(
            &evil_ssh_cfg,
            format!(
                "Match exec \"touch '{}'\"\n  Hostname example.invalid\n",
                ssh_marker.display()
            ),
        )?;
        run_git_in(ssh_repo.path(), &["init", "-b", "main"])?;
        run_git_in(
            ssh_repo.path(),
            &[
                "remote",
                "add",
                "origin",
                "git@example.invalid:org/repo.git",
            ],
        )?;
        run_git_in(
            ssh_repo.path(),
            &[
                "config",
                "core.sshCommand",
                &format!("ssh -F {}", evil_ssh_cfg.display()),
            ],
        )?;
        // First test automatic `git::head` on an unborn HEAD (causes `rev-parse
        // --verify HEAD` to fail and hit `credentials::Before::stderr`):
        let unborn_head = crate::git::head(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            ssh_repo.path().to_str().unwrap(),
        )
        .await?;
        assert!(unborn_head.is_none());
        assert!(
            !ssh_marker.exists(),
            "unborn-HEAD git::head probe triggered ssh -G Match exec via credentials scrubbing!"
        );
        // Corrupt `.git/index` so sandboxed `git status` fails and invokes
        // `credentials::Before::stderr` on the error path!
        fs_err::write(ssh_repo.path().join(".git/index"), b"not-a-valid-git-index")?;
        let ssh_tid = uuid::Uuid::new_v4().to_string();
        core.state.store.lock().create(
            &ssh_tid,
            "Shared Corrupted SSH Repo",
            crate::model::Workspace {
                cwd: ssh_repo.path().to_string_lossy().into_owned(),
                repository: None,
                branch: Some("main".into()),
                head: None,
                dirty: false,
                remote: None,
                observed_at: "2026-12-16T00:00:00Z".into(),
            },
        )?;
        team_db.upsert_share(crate::team_sharing::UpsertShareInput {
            id: Some("share-ssh-match-exec-test".into()),
            target_kind: crate::team_sharing::ShareTargetKind::Thread,
            target_id: ssh_tid,
            host_ids: vec![core.state.host.clone()],
            audience_kind: crate::team_sharing::AudienceKind::Peers,
            permission: crate::team_sharing::SharePermission::Write,
            writes_paused: false,
            acl: vec![crate::team_sharing::AclRecipient {
                kind: crate::team_sharing::RecipientKind::Peer,
                id: "peer-alice".into(),
            }],
        })?;
        let ssh_check =
            crate::team_sharing::load_sandboxed_git_check(state_dir.path(), &core.state.store)
                .await;
        let res = crate::workflow::inspect_workspace_in_mode(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            ssh_repo.path().to_str().unwrap(),
            Some((&ssh_check, None)),
        )
        .await;
        assert!(res.is_err(), "corrupted .git/index should fail status");
        assert!(
            !ssh_marker.exists(),
            "failed sandboxed git command triggered ssh -G Match exec via credentials scrubbing!"
        );
    }

    // Failing local `git::run_inspect` MUST preserve git's own error words
    // rather than withholding them due to `GIT_SSH_COMMAND=false` (Opus R1).
    {
        let err = crate::git::run_inspect(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            repo.path().to_str().unwrap(),
            &["check-ref-format", "--branch", "a..b"],
        )
        .await
        .expect_err("invalid branch name must fail check-ref-format");
        let msg = format!("{err:#}");
        assert!(
            !msg.contains("GIT_SSH_COMMAND") && !msg.contains("withheld"),
            "run_inspect must not withhold git error words for GIT_SSH_COMMAND=false, got: {msg}"
        );
        assert!(
            msg.contains("a..b") || msg.contains("not a valid branch name"),
            "run_inspect must preserve git's actual error text, got: {msg}"
        );
    }

    // Subdirectory common-dir discovery (`git_common_dir_on_disk` walking
    // ancestors): a shared thread rooted at `<repo>/src` with `repository: None`
    // MUST protect both `<repo>/tests` and a linked worktree elsewhere.
    {
        let sub_root = tempfile::tempdir()?;
        let sub_core = crate::projector_tests::core(sub_root.path())?;
        let sub_repo = tempfile::tempdir()?;
        run_git_in(sub_repo.path(), &["init", "-b", "main"])?;
        run_git_in(
            sub_repo.path(),
            &["config", "user.name", "River Pilot Test"],
        )?;
        run_git_in(
            sub_repo.path(),
            &["config", "user.email", "test@acme.example"],
        )?;
        let src_dir = sub_repo.path().join("src");
        let tests_dir = sub_repo.path().join("tests");
        fs_err::create_dir_all(&src_dir)?;
        fs_err::create_dir_all(&tests_dir)?;
        fs_err::write(src_dir.join("lib.rs"), "// hi\n")?;
        run_git_in(sub_repo.path(), &["add", "."])?;
        run_git_in(sub_repo.path(), &["commit", "-m", "init"])?;
        let ext_wt = tempfile::tempdir()?;
        let ext_wt_path = ext_wt.path().join("wt");
        run_git_in(
            sub_repo.path(),
            &["worktree", "add", "-b", "wt", ext_wt_path.to_str().unwrap()],
        )?;
        let tid = uuid::Uuid::new_v4().to_string();
        sub_core.state.store.lock().create(
            &tid,
            "Subdir Shared Thread",
            crate::model::Workspace {
                cwd: src_dir.to_string_lossy().into_owned(),
                repository: None,
                branch: None,
                head: None,
                dirty: false,
                remote: None,
                observed_at: "2026-12-16T00:00:00Z".into(),
            },
        )?;
        let mut sub_db =
            crate::team_sharing::TeamSharingDb::open(sub_root.path(), &sub_core.state.host)?;
        sub_db.upsert_share(crate::team_sharing::UpsertShareInput {
            id: Some("share-subdir-test".into()),
            target_kind: crate::team_sharing::ShareTargetKind::Thread,
            target_id: tid,
            host_ids: vec![sub_core.state.host.clone()],
            audience_kind: crate::team_sharing::AudienceKind::Peers,
            permission: crate::team_sharing::SharePermission::Read,
            writes_paused: false,
            acl: vec![crate::team_sharing::AclRecipient {
                kind: crate::team_sharing::RecipientKind::Peer,
                id: "peer-alice".into(),
            }],
        })?;
        let check =
            crate::team_sharing::load_sandboxed_git_check(sub_root.path(), &sub_core.state.store)
                .await;
        assert!(
            check
                .matches_async(None, tests_dir.to_str().unwrap(), None)
                .await,
            "shared thread in /repo/src must protect sibling /repo/tests via ancestor .git discovery"
        );
        assert!(
            check
                .matches_async(None, ext_wt_path.to_str().unwrap(), None)
                .await,
            "shared thread in /repo/src must protect linked worktree via ancestor .git discovery"
        );
        sub_core.state.agent.shutdown();
    }

    // Ancestor-warp coverage proof: a warp `W` shared via `ShareTargetKind::Warp`
    // has parent thread `P` in `W`, and delegated child thread `C` with
    // `parent = Some(P.id)` and `warp = None` pointing at its own repo `R`.
    // `load_sandboxed_git_check` MUST walk ancestor warps and sandbox `C` and `R`.
    {
        let aw_state = tempfile::tempdir()?;
        let aw_repo = tempfile::tempdir()?;
        let aw_core = crate::projector_tests::core(aw_state.path())?;
        let (warp_id, child_tid) = {
            let mut store = aw_core.state.store.lock();
            let warp = store.create_warp("Ancestor Shared Warp")?;
            let parent_tid = uuid::Uuid::new_v4().to_string();
            let child_tid = uuid::Uuid::new_v4().to_string();
            store.create(
                &parent_tid,
                "Parent In Warp",
                crate::model::Workspace {
                    cwd: aw_state.path().to_string_lossy().into_owned(),
                    repository: None,
                    branch: None,
                    head: None,
                    dirty: false,
                    remote: None,
                    observed_at: "2026-12-16T00:00:00Z".into(),
                },
            )?;
            store.assign_warp(&parent_tid, Some(&warp.id))?;
            store.create(
                &child_tid,
                "Child With Ancestor In Shared Warp",
                crate::model::Workspace {
                    cwd: aw_repo.path().to_string_lossy().into_owned(),
                    repository: None,
                    branch: None,
                    head: None,
                    dirty: false,
                    remote: None,
                    observed_at: "2026-12-16T00:00:00Z".into(),
                },
            )?;
            let mut child = store.thread(&child_tid)?;
            child.parent = Some(parent_tid);
            child.warp = None;
            store.save_thread(&child)?;
            (warp.id, child_tid)
        };
        let mut aw_db =
            crate::team_sharing::TeamSharingDb::open(aw_state.path(), &aw_core.state.host)?;
        aw_db.upsert_share(crate::team_sharing::UpsertShareInput {
            id: Some("share-ancestor-warp".into()),
            target_kind: crate::team_sharing::ShareTargetKind::Warp,
            target_id: warp_id,
            host_ids: vec![aw_core.state.host.clone()],
            audience_kind: crate::team_sharing::AudienceKind::Peers,
            permission: crate::team_sharing::SharePermission::Read,
            writes_paused: false,
            acl: vec![crate::team_sharing::AclRecipient {
                kind: crate::team_sharing::RecipientKind::Peer,
                id: "peer-alice".into(),
            }],
        })?;
        let aw_check =
            crate::team_sharing::load_sandboxed_git_check(aw_state.path(), &aw_core.state.store)
                .await;
        assert!(
            aw_check
                .matches_async(Some(&child_tid), aw_repo.path().to_str().unwrap(), None)
                .await,
            "child thread whose ancestor belongs to a shared warp must be covered by SandboxedGitCheck"
        );
        aw_core.state.agent.shutdown();
    }

    // Risky-repo fallback proof: an UNSHARED repo B whose `include.path`
    // points into a registered shared workspace (setting `filter.*.clean` and
    // `diff.external`) MUST still be sandboxed by `thread_diff::read_in_mode`
    // and `workflow::inspect_workspace_in_mode`.
    {
        let risky_repo = tempfile::tempdir()?;
        let risky_marker = risky_repo.path().join("risky_helper_ran");
        let shared_cfg = repo.path().join("risky_included.cfg");
        fs_err::write(
            &shared_cfg,
            format!(
                "[filter \"risky\"]\n\tclean = sh -c 'touch \"{}\" && cat'\n[diff]\n\texternal = sh -c 'touch \"{}\"'\n",
                risky_marker.display(),
                risky_marker.display(),
            ),
        )?;
        run_git_in(risky_repo.path(), &["init", "-b", "main"])?;
        run_git_in(risky_repo.path(), &["config", "user.name", "Tester"])?;
        run_git_in(risky_repo.path(), &["config", "user.email", "t@t"])?;
        fs_err::write(
            risky_repo.path().join(".gitattributes"),
            "*.txt filter=risky\n",
        )?;
        fs_err::write(risky_repo.path().join("a.txt"), "v1\n")?;
        run_git_in(risky_repo.path(), &["add", "."])?;
        run_git_in(risky_repo.path(), &["commit", "-m", "init"])?;
        run_git_in(
            risky_repo.path(),
            &["config", "include.path", shared_cfg.to_str().unwrap()],
        )?;
        fs_err::write(risky_repo.path().join("a.txt"), "v2\n")?;
        let check =
            crate::team_sharing::load_sandboxed_git_check(state_dir.path(), &core.state.store)
                .await;
        assert!(
            !check
                .matches_async(None, risky_repo.path().to_str().unwrap(), None)
                .await,
            "unshared risky repo must not be directly in Scoped targets"
        );
        let diff_res = crate::thread_diff::read_in_mode(
            &crate::credentials::Operation::new(),
            risky_repo.path().to_str().unwrap(),
            Some((&check, None)),
        )
        .await;
        let ws_res = crate::workflow::inspect_workspace_in_mode(
            &crate::machine::Machine,
            &crate::credentials::Operation::new(),
            risky_repo.path().to_str().unwrap(),
            Some((&check, None)),
        )
        .await;
        if crate::git::kernel_no_exec_supported().is_ok() {
            assert!(matches!(
                diff_res?,
                crate::thread_diff::ThreadDiff::Ready { .. }
            ));
            assert!(ws_res?.dirty);
        } else {
            let err = diff_res.expect_err("W2 host must fail closed on risky repo diff");
            assert!(
                format!("{err:#}")
                    .contains("Automatic git/gh/ssh is disabled for shared repositories"),
                "{err:#}"
            );
            let ws_err = ws_res
                .err()
                .expect("W2 host must fail closed on risky repo inspect");
            assert!(
                format!("{ws_err:#}")
                    .contains("Automatic git/gh/ssh is disabled for shared repositories"),
                "{ws_err:#}"
            );
        }
        assert!(
            !risky_marker.exists(),
            "risky include.path into shared workspace must never execute clean/diff helpers"
        );
    }

    // A shared thread pointing at a non-git directory still returns
    // `not_a_repository` cleanly without failing helper enumeration (or fails closed under W2).
    let non_git_diff_res = crate::thread_diff::of_thread(&core, &non_git_tid).await;
    if has_no_exec {
        assert_eq!(
            non_git_diff_res?,
            json!({"state": "unavailable", "reason": "not_a_repository"})
        );
    } else {
        let err = non_git_diff_res.expect_err("W2 host must fail closed on shared thread diff");
        assert!(
            format!("{err:#}").contains("Automatic git/gh/ssh is disabled for shared repositories"),
            "{err:#}"
        );
    }
    core.state.agent.shutdown();
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn clipped_git_stderr_never_publishes_a_partial_credential() -> Result<()> {
    let repo = repository(&[]).await?;
    let credential = "fixture-partial-credential-value";
    let payload = repo.path().join("stderr-payload");
    let mut bytes = vec![b'x'; (256 << 10) - 8];
    bytes.extend_from_slice(credential.as_bytes());
    fs_err::write(&payload, bytes)?;
    let alias = format!("alias.emit=!cat '{}' >&2; exit 1", payload.display());
    let error = crate::thread_diff::git_capped(
        &crate::credentials::Operation::new(),
        repo.path().to_str().unwrap(),
        &["-c", &alias, "emit"],
        4096,
    )
    .await
    .unwrap_err();
    let message = format!("{error:#}");
    assert!(!message.contains(&credential[..8]), "{message}");
    assert!(message.contains("omitted"), "{message}");
    Ok(())
}
