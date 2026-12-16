use std::time::{Duration, SystemTime};

use anyhow::Result;

use crate::files::video_type;
use crate::made_images::{MAX_KEPT, MAX_NAMED, copy_name, keep, made_since, named_images};

const MP4: &[u8] = b"\0\0\0\x14ftypisom\0\0\0\0isom";

#[test]
fn a_command_names_the_videos_it_writes_and_prints() {
    let named = named_images(
        "python render.py --out=out/frame.mp4 && cp a.JPG b.webp",
        "Saved out/frame.mp4. x.png y.jpeg ~/shots/home.gif\nwrote ~/shots/home.mov.\nsee https://example.com/x.mp4",
    );
    assert_eq!(named, ["out/frame.mp4", "~/shots/home.mov"]);
}

#[test]
fn a_glob_a_variable_or_a_bare_extension_is_no_video() {
    assert!(named_images("ls assets/*.mp4 $OUT.mp4 .mp4 dir/.mp4", "").is_empty());
}

#[test]
fn names_are_bounded() {
    let command = (0..MAX_NAMED + 5)
        .map(|n| format!("{n}.mp4 "))
        .collect::<String>();
    assert_eq!(named_images(&command, "").len(), MAX_NAMED);
}

#[test]
fn the_bytes_say_what_a_video_is() {
    assert_eq!(video_type(b"\x89PNG\r\n\x1a\n"), None);
    assert_eq!(video_type(MP4), Some("video/mp4"));
    assert_eq!(
        video_type(b"\0\0\0\x14ftypqt  \0\0\0\0qt  "),
        Some("video/quicktime")
    );
    assert_eq!(video_type(b"<svg></svg>"), None);
    assert_eq!(
        named_images("ffmpeg -i in.avi out/demo.mp4 && cp a.MOV b.webm", ""),
        ["out/demo.mp4", "a.MOV", "b.webm"]
    );
    assert!(copy_name("c1", 0, "video/mp4").ends_with(".mp4"));
    assert!(copy_name("c1", 1, "video/quicktime").ends_with(".mov"));
    assert!(copy_name("c1", 2, "video/webm").ends_with(".webm"));
}

#[test]
fn only_videos_written_since_the_call_started_count() -> Result<()> {
    let workspace = tempfile::tempdir()?;
    fs_err::create_dir_all(workspace.path().join("out"))?;
    fs_err::write(workspace.path().join("out/frame.mp4"), MP4)?;
    fs_err::write(workspace.path().join("fake.mp4"), b"\x89PNG\r\n\x1a\n")?;
    let named = [
        "out/frame.mp4",
        "fake.mp4",
        "missing.mp4",
        "./out/frame.mp4",
    ]
    .map(String::from);

    let before = SystemTime::now() - Duration::from_secs(5);
    let made = made_since(workspace.path(), None, before, &named);
    assert_eq!(made.len(), 1, "one real video, once: {made:?}");
    assert_eq!(made[0].media_type, "video/mp4");
    assert_eq!(made[0].bytes, MP4);
    assert!(made[0].path.ends_with("out/frame.mp4"));

    // Written well before the call: a listing of old videos shows none of them.
    let after = SystemTime::now() + Duration::from_secs(60);
    assert!(made_since(workspace.path(), None, after, &named).is_empty());
    Ok(())
}

#[test]
fn a_home_path_needs_a_home_and_kept_videos_are_bounded() -> Result<()> {
    let home = tempfile::tempdir()?;
    let named: Vec<String> = (0..MAX_KEPT + 2)
        .map(|n| {
            fs_err::write(home.path().join(format!("{n}.mp4")), MP4)?;
            Ok(format!("~/{n}.mp4"))
        })
        .collect::<Result<_>>()?;
    let since = SystemTime::now() - Duration::from_secs(5);
    assert!(made_since(home.path(), None, since, &named).is_empty());
    assert_eq!(
        made_since(home.path(), Some(home.path()), since, &named).len(),
        MAX_KEPT
    );
    Ok(())
}

#[test]
fn copies_are_kept_under_hashed_names_with_the_files_own_names() -> Result<()> {
    let workspace = tempfile::tempdir()?;
    fs_err::write(workspace.path().join("frame.mp4"), MP4)?;
    let since = SystemTime::now() - Duration::from_secs(5);
    let made = made_since(workspace.path(), None, since, &["frame.mp4".to_owned()]);
    let captures = tempfile::tempdir()?;
    let directory = captures.path().join("thread");
    fs_err::create_dir_all(&directory)?;
    let attachments = keep(&directory, "call/../1", &made)?;
    assert_eq!(attachments.len(), 1);
    assert_eq!(attachments[0].name, "frame.mp4");
    assert_eq!(attachments[0].media_type, "video/mp4");
    let copy = directory.join(copy_name("call/../1", 0, "video/mp4"));
    assert_eq!(attachments[0].path, copy.to_string_lossy());
    assert_eq!(fs_err::read(&copy)?, MP4);
    assert_ne!(
        copy_name("call", 0, "video/mp4"),
        copy_name("call", 1, "video/mp4")
    );
    Ok(())
}

#[test]
fn a_shell_call_that_never_ran_reads_nothing() {
    use river_pilot_harness::Item;
    let arguments = r#"{"command":"ffmpeg -i secret.mp4 crop.mp4"}"#;
    let ran = |exit_code| {
        let mut item = Item::tool_output("call", "", false);
        if let Item::FunctionCallOutput(output) = &mut item {
            output.exit_code = exit_code;
        }
        item
    };
    let videos = |item: &Item| crate::agent::shell_pictures_for_test("bash", arguments, item);
    assert_eq!(
        videos(&ran(Some(0))),
        Some(vec!["secret.mp4".to_owned(), "crop.mp4".to_owned()])
    );
    // A command that ran and failed may still have written a video.
    assert!(videos(&ran(Some(1))).is_some());
    // Declined, cut off, untranslatable, or ended by a signal or the timeout.
    for refused in [
        Item::tool_output("call", "Declined by the user.", true),
        Item::tool_output(
            "call",
            "Error: your response hit the output token limit",
            true,
        ),
        ran(None),
    ] {
        assert_eq!(videos(&refused), None);
    }
    assert_eq!(
        crate::agent::shell_pictures_for_test("read_file", arguments, &ran(Some(0))),
        None
    );
}
