use anyhow::Result;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::json;
use uuid::Uuid;

use crate::action::Actor;
use crate::files::video_type;
use crate::session::Request;

#[test]
fn sniffs_mp4_mov_webm_and_rejects_still_heic_avif_and_text() {
    let mp4 = b"\x00\x00\x00\x14ftypisom\x00\x00\x00\x00isom";
    let mov = b"\x00\x00\x00\x14ftypqt  \x00\x00\x00\x00qt  ";
    let webm = [
        0x1A, 0x45, 0xDF, 0xA3, 0x87, 0x42, 0x82, 0x84, b'w', b'e', b'b', b'm', 0, 0, 0, 0,
    ];
    assert_eq!(video_type(mp4), Some("video/mp4"));
    assert_eq!(video_type(mov), Some("video/quicktime"));
    assert_eq!(video_type(&webm), Some("video/webm"));

    let heic = [
        0x00, 0x00, 0x00, 0x18, b'f', b't', b'y', b'p', b'h', b'e', b'i', b'c', 0, 0, 0, 0, b'm',
        b'i', b'f', b'1', b'h', b'e', b'i', b'c',
    ];
    let avif = [
        0x00, 0x00, 0x00, 0x18, b'f', b't', b'y', b'p', b'a', b'v', b'i', b'f', 0, 0, 0, 0, b'm',
        b'i', b'f', b'1', b'a', b'v', b'i', b'f',
    ];
    assert_eq!(video_type(&heic), None);
    assert_eq!(video_type(&avif), None);
    assert_eq!(video_type(b"# Markdown document\n"), None);
}

#[tokio::test]
async fn media_slice_streams_verified_videos_and_refuses_non_video_and_git_paths() -> Result<()> {
    let root = tempfile::tempdir()?;
    let core = crate::projector_tests::core(root.path())?;
    let ws = tempfile::tempdir()?;
    fs_err::create_dir_all(ws.path().join(".git"))?;
    let git_cfg = ws.path().join(".git/config");
    fs_err::write(&git_cfg, "[core]\n\trepositoryformatversion = 0\n")?;

    let tid = Uuid::new_v4().to_string();
    crate::workflow::execute(
        &core,
        &tid,
        "create",
        json!({"title": "Video Slice Confinement", "cwd": ws.path()}),
        false,
    )
    .await?;

    let att_dir = root.path().join("attachments");
    fs_err::create_dir_all(&att_dir)?;
    let clip_path = att_dir.join("demo.mp4");
    let mut payload = b"\x00\x00\x00\x14ftypisom\x00\x00\x00\x00isom".to_vec();
    payload.extend_from_slice(&[0xAB; 1200]);
    fs_err::write(&clip_path, &payload)?;

    let mut reassembled = Vec::new();
    let mut offset = 0u64;
    loop {
        let slice = crate::remote_control::answer(
            &core,
            "read_media_slice",
            json!({"path": clip_path, "cwd": "", "offset": offset, "length": 512}),
        )
        .await?;
        assert_eq!(slice["mediaType"], json!("video/mp4"));
        let chunk = STANDARD.decode(slice["bytesBase64"].as_str().unwrap_or(""))?;
        offset += chunk.len() as u64;
        reassembled.extend_from_slice(&chunk);
        if slice["eof"] == json!(true) {
            break;
        }
    }
    assert_eq!(reassembled, payload);

    let cap_dir = root.path().join("captures").join(&tid);
    fs_err::create_dir_all(&cap_dir)?;
    let cap_text = cap_dir.join("secret-tool-output.txt");
    fs_err::write(&cap_text, "sensitive tool stdout")?;
    assert!(
        crate::remote_control::answer(
            &core,
            "read_media_slice",
            json!({"path": cap_text, "cwd": "", "offset": 0, "length": 64}),
        )
        .await
        .is_err()
    );
    assert!(
        crate::session::handle_in(
            &core,
            Actor::Peer("peer-1".into()),
            Request::ReadMediaSlice {
                path: git_cfg.to_string_lossy().into_owned(),
                cwd: ws.path().to_string_lossy().into_owned(),
                offset: 0,
                length: 64,
                host: None,
            },
            None,
        )
        .await
        .is_err()
    );
    Ok(())
}

#[tokio::test]
async fn attachment_preview_downscales_large_images_and_extracts_video_posters() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let png_path = dir.path().join("photo.png");
    let big = image::RgbImage::from_pixel(1200, 900, image::Rgb([32, 128, 224]));
    let mut png_bytes = Vec::new();
    image::DynamicImage::ImageRgb8(big).write_to(
        &mut std::io::Cursor::new(&mut png_bytes),
        image::ImageFormat::Png,
    )?;
    fs_err::write(&png_path, &png_bytes)?;

    let preview = crate::files::read_attachment_preview(
        png_path.to_string_lossy().into_owned(),
        String::new(),
    )
    .await?;
    match preview {
        crate::files::AttachmentPreview::Image { url, size, .. } => {
            assert_eq!(size, Some(png_bytes.len() as u64));
            let b64 = url.split_once(";base64,").map(|(_, d)| d).unwrap_or("");
            let thumb_bytes = STANDARD.decode(b64)?;
            let decoded = image::load_from_memory(&thumb_bytes)?;
            assert!(decoded.width() <= 360 && decoded.height() <= 360);
        }
        other => anyhow::bail!("expected downscaled image preview, got {other:?}"),
    }

    let mp4_path = dir.path().join("clip.mp4");
    if let Ok(st) = std::process::Command::new("ffmpeg")
        .args([
            "-y",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=orange:s=640x360:d=1",
            "-pix_fmt",
            "yuv420p",
        ])
        .arg(&mp4_path)
        .status()
        && st.success()
        && mp4_path.exists()
    {
        let vid_preview = crate::files::read_attachment_preview(
            mp4_path.to_string_lossy().into_owned(),
            String::new(),
        )
        .await?;
        assert!(
            matches!(vid_preview, crate::files::AttachmentPreview::Image { .. }),
            "expected lightweight poster image preview for MP4, got {vid_preview:?}"
        );
    }

    // A PNG header declaring oversized dimensions (20000x20000 > 8192 limit) is rejected by
    // `image::Limits` before allocating a multi-GB pixel buffer, falling back cleanly to Binary.
    let bomb_path = dir.path().join("oversized-dims.png");
    let mut bomb = vec![
        0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
        0x00, 0x00, 0x00, 0x0D, // IHDR length = 13
        b'I', b'H', b'D', b'R', // IHDR type
        0x00, 0x00, 0x4E, 0x20, // width = 20000
        0x00, 0x00, 0x4E, 0x20, // height = 20000
        0x08, 0x06, 0x00, 0x00, 0x00, // 8-bit RGBA
        0x98, 0x57, 0x5F, 0x5B, // CRC
    ];
    bomb.extend_from_slice(&[0u8; 32]);
    fs_err::write(&bomb_path, &bomb)?;
    let bomb_preview = crate::files::read_attachment_preview(
        bomb_path.to_string_lossy().into_owned(),
        String::new(),
    )
    .await?;
    assert!(
        matches!(bomb_preview, crate::files::AttachmentPreview::Binary { .. }),
        "oversized-dimension PNG must fall back to Binary instead of decoding: {bomb_preview:?}"
    );
    Ok(())
}

#[tokio::test]
async fn captured_markdown_video_replays_slices_after_original_file_disappears() -> Result<()> {
    let root = tempfile::tempdir()?;
    let core = crate::projector_tests::core(root.path())?;
    let ws = tempfile::tempdir()?;
    let scratch = tempfile::tempdir()?;

    let tid = Uuid::new_v4().to_string();
    crate::workflow::execute(
        &core,
        &tid,
        "create",
        json!({"title": "Captured Markdown Video", "cwd": ws.path()}),
        false,
    )
    .await?;

    let orig_clip = scratch.path().join("ephemeral.mp4");
    let mut payload = b"\x00\x00\x00\x14ftypisom\x00\x00\x00\x00isom".to_vec();
    payload.extend_from_slice(&[0x5A; 640]);
    fs_err::write(&orig_clip, &payload)?;

    crate::markdown_images::capture(
        &core,
        &tid,
        vec![format!(
            "Recorded clip: ![walkthrough]({})",
            orig_clip.display()
        )],
    )
    .await;
    fs_err::remove_file(&orig_clip)?;

    let slice = crate::session::handle_in(
        &core,
        Actor::User,
        Request::ReadMediaSlice {
            path: orig_clip.to_string_lossy().into_owned(),
            cwd: ws.path().to_string_lossy().into_owned(),
            offset: 0,
            length: 1024,
            host: None,
        },
        None,
    )
    .await?;
    assert_eq!(slice["mediaType"], json!("video/mp4"));
    let decoded = STANDARD.decode(slice["bytesBase64"].as_str().unwrap_or(""))?;
    assert_eq!(decoded, payload);

    // A captured clip cited from inside `.git/` (either directly or via symlink) must still be
    // refused by `ReadMediaSlice` even after the original `.git` file is removed.
    let git_dir = ws.path().join(".git");
    fs_err::create_dir_all(&git_dir)?;
    let git_clip = git_dir.join("hook-clip.mp4");
    fs_err::write(&git_clip, &payload)?;
    crate::markdown_images::capture(
        &core,
        &tid,
        vec![format!("![git-clip]({})", git_clip.display())],
    )
    .await;
    fs_err::remove_file(&git_clip)?;

    for actor in [
        Actor::User,
        Actor::Peer("peer-1".into()),
        Actor::RemoteControl,
    ] {
        assert!(
            crate::session::handle_in(
                &core,
                actor,
                Request::ReadMediaSlice {
                    path: git_clip.to_string_lossy().into_owned(),
                    cwd: ws.path().to_string_lossy().into_owned(),
                    offset: 0,
                    length: 256,
                    host: None,
                },
                None,
            )
            .await
            .is_err(),
            "ReadMediaSlice must refuse captured .git video path"
        );
    }

    // Also cover a workspace symlink (`alias.mp4 -> .git/target.mp4`) captured before both the
    // symlink and `.git/target.mp4` are removed: `alias.mp4` itself has no `.git` component, so
    // `read_captured_media_slice` must reject the row via its recorded `canonical_path`.
    #[cfg(unix)]
    {
        let git_target = git_dir.join("symlinked-target.mp4");
        fs_err::write(&git_target, &payload)?;
        let alias_link = ws.path().join("alias.mp4");
        std::os::unix::fs::symlink(&git_target, &alias_link)?;
        crate::markdown_images::capture(
            &core,
            &tid,
            vec![format!("![alias]({})", alias_link.display())],
        )
        .await;
        fs_err::remove_file(&alias_link)?;
        fs_err::remove_file(&git_target)?;

        for actor in [
            Actor::User,
            Actor::Peer("peer-1".into()),
            Actor::RemoteControl,
        ] {
            assert!(
                crate::session::handle_in(
                    &core,
                    actor,
                    Request::ReadMediaSlice {
                        path: alias_link.to_string_lossy().into_owned(),
                        cwd: ws.path().to_string_lossy().into_owned(),
                        offset: 0,
                        length: 256,
                        host: None,
                    },
                    None,
                )
                .await
                .is_err(),
                "ReadMediaSlice must refuse captured symlink whose canonical_path lay inside .git"
            );
        }
    }
    Ok(())
}
