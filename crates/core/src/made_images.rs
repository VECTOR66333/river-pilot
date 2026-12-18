//! Keep videos written and named by a shell command. Pictures stay in the
//! workspace unless the agent explicitly views or links them.

use std::collections::HashSet;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use sha2::Digest;

/// The tools whose calls run a shell command.
pub const SHELL_TOOLS: [&str; 2] = ["bash", "shell"];
/// At most this many videos are kept for one command.
pub const MAX_KEPT: usize = 4;
/// At most this many named paths are looked at for one command, first named first.
pub const MAX_NAMED: usize = 16;
/// The largest video kept.
pub const MAX_BYTES: u64 = 16 * 1024 * 1024;
/// File systems round modification times: a file this much older than the
/// call's start still counts as written by it.
const CLOCK_SLACK: Duration = Duration::from_secs(2);

/// A video a command made, read from `path`.
#[derive(Debug, PartialEq, Eq)]
pub struct Made {
    pub path: PathBuf,
    pub media_type: &'static str,
    pub bytes: Vec<u8>,
}

/// The video files `command` and its `output` name, each once, in the order
/// named and at most `MAX_NAMED`: a path ending in a video extension.
/// A URL or a glob is not a file the command made.
pub fn named_images(command: &str, output: &str) -> Vec<String> {
    let mut named: Vec<String> = Vec::new();
    for text in [command, output] {
        for word in text.split(|c: char| c.is_whitespace() || "\"'`()[]{}<>,;=|&".contains(c)) {
            let word = word.trim_end_matches(['.', ':', '!', '?']);
            let word = word.strip_prefix("file://").unwrap_or(word);
            if is_image_name(word) && !named.iter().any(|seen| seen == word) {
                named.push(word.to_owned());
                if named.len() == MAX_NAMED {
                    return named;
                }
            }
        }
    }
    named
}

fn is_image_name(word: &str) -> bool {
    let lower = word.to_ascii_lowercase();
    let stem = [".mp4", ".mov", ".webm"]
        .iter()
        .find_map(|extension| lower.strip_suffix(extension));
    stem.is_some_and(|stem| !stem.is_empty() && !stem.ends_with('/'))
        && !word.contains("://")
        && !word.contains(['*', '?', '$'])
}

/// The videos among `named` written at or after `since`, read: each a
/// regular file of at most `MAX_BYTES` with a supported video header,
/// at most `MAX_KEPT` of them. A relative path is the
/// workspace's, and `~/` the home folder's.
pub fn made_since(
    workspace: &Path,
    home: Option<&Path>,
    since: SystemTime,
    named: &[String],
) -> Vec<Made> {
    let mut made = Vec::new();
    let mut seen = HashSet::new();
    for name in named {
        let path = match (name.strip_prefix("~/"), home) {
            (Some(rest), Some(home)) => home.join(rest),
            (Some(_), None) => continue,
            (None, _) => workspace.join(name),
        };
        let Ok(real) = fs_err::canonicalize(&path) else {
            continue;
        };
        if !seen.insert(real.clone()) {
            continue;
        }
        let Some(bytes) = read_made(&real, since) else {
            continue;
        };
        let Some(media_type) = crate::files::video_type(&bytes) else {
            continue;
        };
        made.push(Made {
            path: real,
            media_type,
            bytes,
        });
        if made.len() == MAX_KEPT {
            break;
        }
    }
    made
}

/// The bytes of `path` when it is a regular file written since `since`, of at most `MAX_BYTES`.
fn read_made(path: &Path, since: SystemTime) -> Option<Vec<u8>> {
    let file = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(path)
                .ok()?
        }
        #[cfg(not(unix))]
        {
            fs_err::File::open(path).ok()?.into_file()
        }
    };
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() > MAX_BYTES {
        return None;
    }
    if metadata
        .modified()
        .ok()?
        .checked_add(CLOCK_SLACK)
        .is_some_and(|latest| latest < since)
    {
        return None;
    }
    let mut bytes = Vec::new();
    // A file still growing is read only up to the limit, and then refused.
    file.take(MAX_BYTES + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 <= MAX_BYTES).then_some(bytes)
}

/// The name of the copy of call `call_id`'s `index`th video in the thread's
/// captures directory: a hash, as a viewed image's is, since the call ID is
/// the provider's and may hold anything.
pub fn copy_name(call_id: &str, index: usize, media_type: &str) -> String {
    let extension = match media_type {
        "video/quicktime" => "mov",
        "video/webm" => "webm",
        _ => "mp4",
    };
    let digest = sha2::Sha256::digest(format!("{call_id}\0{index}").as_bytes());
    format!("made-{}.{extension}", hex::encode(&digest[..16]))
}

/// Copies `made` into `directory`, which the caller has made, and returns
/// each copy's transcript attachment, named as the file the command wrote.
pub fn keep(
    directory: &Path,
    call_id: &str,
    made: &[Made],
) -> anyhow::Result<Vec<crate::model::Attachment>> {
    made.iter()
        .enumerate()
        .map(|(index, image)| {
            let path = directory.join(copy_name(call_id, index, image.media_type));
            anyhow::ensure!(
                path.parent() == Some(directory),
                "made image path {} escaped {}",
                path.display(),
                directory.display()
            );
            fs_err::write(&path, &image.bytes)?;
            Ok(crate::model::Attachment {
                path: path.to_string_lossy().into_owned(),
                name: image.path.file_name().map_or_else(
                    || copy_name(call_id, index, image.media_type),
                    |name| name.to_string_lossy().into_owned(),
                ),
                media_type: image.media_type.to_owned(),
            })
        })
        .collect()
}
