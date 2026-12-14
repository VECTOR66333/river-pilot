//! Minimal video container magic-byte sniffer (`MP4`, `MOV`, `WebM`) and Gemini
//! Interactions native video loader.

use std::path::Path;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};

/// Maximum inline video size (`20 MiB`, matching `ATTACHMENT_LIMIT`).
pub const MAX_VIDEO_BYTES: usize = 20 * 1024 * 1024;

/// Sniffs MP4 (`video/mp4`), QuickTime MOV (`video/quicktime`), and WebM
/// (`video/webm`) from leading magic bytes, excluding HEIC/HEIF/AVIF still
/// image containers that share ISO-BMFF `ftyp`.
pub fn video_type(bytes: &[u8]) -> Option<&'static str> {
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        let brand = &bytes[8..12];
        if brand == b"qt  " {
            return Some("video/quicktime");
        }
        const MP4_BRANDS: &[&[u8; 4]] = &[
            b"isom", b"iso2", b"iso4", b"iso5", b"iso6", b"mp41", b"mp42", b"M4V ", b"M4VH",
            b"M4VP", b"avc1", b"hvc1", b"hev1", b"dash", b"MSNV", b"3gp4", b"3gp5", b"f4v ",
            b"mp71", b"NDSC", b"NDSH", b"NDSM", b"NDSP", b"NDSS", b"NDXC", b"NDXH", b"NDXM",
            b"NDXP", b"NDXS",
        ];
        if MP4_BRANDS.contains(&brand.try_into().ok()?) {
            return Some("video/mp4");
        }
        const STILL_BRANDS: &[&[u8; 4]] = &[
            b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1", b"avif", b"avis",
        ];
        if STILL_BRANDS.iter().any(|b| *b == brand) {
            return None;
        }
        let box_len = (u32::from_be_bytes(bytes[0..4].try_into().ok()?) as usize)
            .min(bytes.len())
            .min(64);
        if box_len >= 20 {
            for compat in bytes[16..box_len].chunks_exact(4) {
                if compat == b"qt  " {
                    return Some("video/quicktime");
                }
                if let Ok(arr) = compat.try_into()
                    && MP4_BRANDS.contains(&arr)
                {
                    return Some("video/mp4");
                }
            }
        }
        return None;
    }

    if bytes.len() >= 16 && bytes[0..4] == [0x1A, 0x45, 0xDF, 0xA3] {
        let head = &bytes[..bytes.len().min(96)];
        for idx in 4..head.len().saturating_sub(6) {
            if head[idx] == 0x42 && head[idx + 1] == 0x82 {
                let len = (head[idx + 2] & 0x7F) as usize;
                let start = idx + 3;
                if len >= 4 && start + len <= head.len() && &head[start..start + 4] == b"webm" {
                    return Some("video/webm");
                }
            }
        }
    }

    None
}

/// Checks whether `path` starts with supported MP4, QuickTime MOV, or WebM magic bytes.
pub fn is_supported_video_file(path: &Path) -> bool {
    use std::io::Read as _;
    let Ok(file) = fs_err::File::open(path) else {
        return false;
    };
    let mut head = [0u8; 96];
    let Ok(n) = file.take(96).read(&mut head) else {
        return false;
    };
    video_type(&head[..n]).is_some()
}

/// When `path` is a regular file `<= 20 MiB` whose magic bytes identify a supported
/// MP4, QuickTime MOV, or WebM container, returns a Gemini Interactions native
/// `{"type": "video", "mime_type": ..., "data": ...}` content block.
pub fn try_load_gemini_video_part(path: &Path) -> Option<Value> {
    let meta = fs_err::metadata(path).ok()?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_VIDEO_BYTES as u64 {
        return None;
    }
    let bytes = fs_err::read(path).ok()?;
    if bytes.is_empty() || bytes.len() > MAX_VIDEO_BYTES {
        return None;
    }
    let mime = video_type(&bytes)?;
    Some(json!({
        "type": "video",
        "mime_type": mime,
        "data": STANDARD.encode(&bytes),
    }))
}
