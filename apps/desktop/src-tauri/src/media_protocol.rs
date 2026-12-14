//! Confined HTTP `206 Partial Content` streaming URI scheme (`<url_scheme>-media:`)
//! serving magic-byte-verified MP4, MOV, and WebM video slices to `<video>` elements
//! in the main window across local and linked peer hosts without multi-MB base64
//! `data:` URLs in webview memory.

use std::collections::{HashMap, VecDeque};
use std::sync::OnceLock;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use parking_lot::Mutex;
use river_pilot_core::files::MAX_MEDIA_SLICE_BYTES;
use river_pilot_core::session::Request;
use tauri::{
    Manager, Runtime, UriSchemeContext, UriSchemeResponder,
    http::{Method, Request as HttpRequest, Response as HttpResponse, StatusCode, header},
};
use uuid::Uuid;

use crate::app::Hub;

const MAX_REGISTERED_STREAMS: usize = 256;

/// Active custom URI scheme serving streaming video to `<video>` elements in the main window.
pub fn scheme() -> &'static str {
    static SCHEME: OnceLock<String> = OnceLock::new();
    SCHEME.get_or_init(|| {
        format!(
            "{}-media",
            river_pilot_core::flavor::current().installer.url_scheme
        )
    })
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct StreamKey {
    host: Option<String>,
    cwd: String,
    path: String,
}

#[derive(Default)]
pub struct MediaStreams {
    inner: Mutex<MediaStreamsInner>,
}

#[derive(Default)]
struct MediaStreamsInner {
    by_id: HashMap<String, StreamKey>,
    by_key: HashMap<StreamKey, String>,
    order: VecDeque<String>,
}

impl MediaStreams {
    pub fn register(&self, path: String, cwd: String, host: Option<String>) -> String {
        let key = StreamKey { host, cwd, path };
        let mut guard = self.inner.lock();
        if let Some(existing) = guard.by_key.get(&key).cloned() {
            if let Some(pos) = guard.order.iter().position(|id| id == &existing) {
                guard.order.remove(pos);
                guard.order.push_back(existing.clone());
            }
            return media_url_for(&existing, &key.path, cfg!(windows));
        }
        let id = Uuid::new_v4().simple().to_string();
        if guard.order.len() >= MAX_REGISTERED_STREAMS
            && let Some(evicted) = guard.order.pop_front()
            && let Some(old_key) = guard.by_id.remove(&evicted)
        {
            guard.by_key.remove(&old_key);
        }
        guard.order.push_back(id.clone());
        guard.by_key.insert(key.clone(), id.clone());
        guard.by_id.insert(id.clone(), key.clone());
        media_url_for(&id, &key.path, cfg!(windows))
    }

    fn lookup(&self, stream_id: &str) -> Option<StreamKey> {
        self.inner.lock().by_id.get(stream_id).cloned()
    }
}

fn media_url_for(stream_id: &str, path: &str, windows: bool) -> String {
    let media_scheme = scheme();
    let ext = std::path::Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .filter(|e| e.len() <= 8 && e.chars().all(|c| c.is_ascii_alphanumeric()))
        .unwrap_or("mp4");
    if windows {
        format!("http://{media_scheme}.{stream_id}.localhost/media.{ext}")
    } else {
        format!("{media_scheme}://{stream_id}/media.{ext}")
    }
}

fn extract_stream_id(host: &str) -> Option<&str> {
    let id = host.strip_suffix(".localhost").unwrap_or(host);
    (id.len() == 32 && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))).then_some(id)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ParsedRange {
    /// `bytes=start-end` (inclusive) or `bytes=start-` (`end == None`).
    FromStart { start: u64, end: Option<u64> },
    /// `bytes=-suffix` (last `suffix` bytes).
    Suffix { length: u64 },
}

fn parse_range_header(value: &str) -> Option<ParsedRange> {
    let rest = value.trim().strip_prefix("bytes=")?;
    // Multi-range requests are not needed by HTML5 `<video>`; take single range only.
    if rest.contains(',') {
        return None;
    }
    let (left, right) = rest.split_once('-')?;
    let left = left.trim();
    let right = right.trim();
    if left.is_empty() {
        let length: u64 = right.parse().ok()?;
        if length == 0 {
            return None;
        }
        return Some(ParsedRange::Suffix { length });
    }
    let start: u64 = left.parse().ok()?;
    let end = if right.is_empty() {
        None
    } else {
        let parsed_end: u64 = right.parse().ok()?;
        if parsed_end < start {
            return None;
        }
        Some(parsed_end)
    };
    Some(ParsedRange::FromStart { start, end })
}

fn empty_response(status: StatusCode) -> HttpResponse<Vec<u8>> {
    HttpResponse::builder()
        .status(status)
        .header("X-Content-Type-Options", "nosniff")
        .header("Cross-Origin-Resource-Policy", "cross-origin")
        .body(Vec::new())
        .unwrap_or_else(|_| HttpResponse::new(Vec::new()))
}

fn build_media_response(
    method: &Method,
    parsed_range: Option<ParsedRange>,
    media_type: &str,
    total_bytes: u64,
    actual_offset: u64,
    bytes: Vec<u8>,
) -> HttpResponse<Vec<u8>> {
    let status = if parsed_range.is_some() && total_bytes > 0 {
        StatusCode::PARTIAL_CONTENT
    } else {
        StatusCode::OK
    };

    // Windows WebView2 serves the main window from `http://tauri.localhost` and media
    // streams from `http://<scheme>.<id>.localhost` (a distinct origin), so responses
    // must set `Cross-Origin-Resource-Policy: cross-origin` while `protocol()` enforces
    // `ctx.webview_label() == "main"` and a registered 128-bit stream token.
    let mut builder = HttpResponse::builder()
        .status(status)
        .header(header::CONTENT_TYPE, media_type)
        .header(header::ACCEPT_RANGES, "bytes")
        .header("X-Content-Type-Options", "nosniff")
        .header("Cross-Origin-Resource-Policy", "cross-origin");

    if status == StatusCode::PARTIAL_CONTENT && !bytes.is_empty() {
        let end_inclusive = actual_offset + (bytes.len() as u64) - 1;
        builder = builder.header(
            header::CONTENT_RANGE,
            format!("bytes {actual_offset}-{end_inclusive}/{total_bytes}"),
        );
        builder = builder.header(
            header::CONTENT_LENGTH,
            if method == Method::HEAD {
                total_bytes.saturating_sub(actual_offset)
            } else {
                bytes.len() as u64
            },
        );
    } else {
        builder = builder.header(
            header::CONTENT_LENGTH,
            if method == Method::HEAD {
                total_bytes
            } else {
                bytes.len() as u64
            },
        );
    }

    let body = if method == Method::HEAD {
        Vec::new()
    } else {
        bytes
    };
    builder
        .body(body)
        .unwrap_or_else(|_| empty_response(StatusCode::INTERNAL_SERVER_ERROR))
}

#[tauri::command]
pub fn open_media_stream(
    path: String,
    cwd: String,
    host: Option<String>,
    streams: tauri::State<'_, MediaStreams>,
) -> String {
    streams.register(path, cwd, host)
}

pub fn protocol<R: Runtime>(
    ctx: UriSchemeContext<'_, R>,
    request: HttpRequest<Vec<u8>>,
    responder: UriSchemeResponder,
) {
    if ctx.webview_label() != "main" {
        responder.respond(empty_response(StatusCode::NOT_FOUND));
        return;
    }
    let method = request.method().clone();
    if method != Method::GET && method != Method::HEAD {
        responder.respond(empty_response(StatusCode::METHOD_NOT_ALLOWED));
        return;
    }
    let Some(uri_host) = request.uri().host() else {
        responder.respond(empty_response(StatusCode::NOT_FOUND));
        return;
    };
    let Some(stream_id) = extract_stream_id(uri_host) else {
        responder.respond(empty_response(StatusCode::NOT_FOUND));
        return;
    };
    let Some(stream) = ctx.app_handle().state::<MediaStreams>().lookup(stream_id) else {
        responder.respond(empty_response(StatusCode::NOT_FOUND));
        return;
    };
    let Some(hub) = ctx
        .app_handle()
        .try_state::<Hub>()
        .map(|state| state.0.clone())
    else {
        responder.respond(empty_response(StatusCode::SERVICE_UNAVAILABLE));
        return;
    };

    let range_header = request
        .headers()
        .get(header::RANGE)
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);

    tauri::async_runtime::spawn(async move {
        let parsed_range = range_header.as_deref().and_then(parse_range_header);
        if range_header.is_some() && parsed_range.is_none() {
            responder.respond(empty_response(StatusCode::RANGE_NOT_SATISFIABLE));
            return;
        }

        // For suffix ranges (`bytes=-N`) or `HEAD`, probe total size with a 1-byte read first.
        let (offset, length) = match parsed_range {
            Some(ParsedRange::FromStart { start, end }) => {
                let wanted = match end {
                    Some(e) => e
                        .saturating_sub(start)
                        .saturating_add(1)
                        .min(MAX_MEDIA_SLICE_BYTES as u64) as usize,
                    None => MAX_MEDIA_SLICE_BYTES,
                };
                (
                    start,
                    if method == Method::HEAD {
                        1
                    } else {
                        wanted.max(1)
                    },
                )
            }
            Some(ParsedRange::Suffix { length: suffix_len }) => {
                let Ok(probe) = hub
                    .request(Request::ReadMediaSlice {
                        path: stream.path.clone(),
                        cwd: stream.cwd.clone(),
                        offset: 0,
                        length: 1,
                        host: stream.host.clone(),
                    })
                    .await
                else {
                    responder.respond(empty_response(StatusCode::NOT_FOUND));
                    return;
                };
                let total = probe["totalBytes"].as_u64().unwrap_or(0);
                let take = suffix_len.min(total).min(MAX_MEDIA_SLICE_BYTES as u64);
                let start = total.saturating_sub(take);
                (
                    start,
                    if method == Method::HEAD {
                        1
                    } else {
                        (take as usize).max(1)
                    },
                )
            }
            None => (
                0,
                if method == Method::HEAD {
                    1
                } else {
                    MAX_MEDIA_SLICE_BYTES
                },
            ),
        };

        let Ok(value) = hub
            .request(Request::ReadMediaSlice {
                path: stream.path.clone(),
                cwd: stream.cwd.clone(),
                offset,
                length,
                host: stream.host.clone(),
            })
            .await
        else {
            responder.respond(empty_response(StatusCode::NOT_FOUND));
            return;
        };

        let media_type = value["mediaType"]
            .as_str()
            .unwrap_or("video/mp4")
            .to_owned();
        let total_bytes = value["totalBytes"].as_u64().unwrap_or(0);
        let actual_offset = value["offset"].as_u64().unwrap_or(offset);
        let Ok(mut bytes) = STANDARD.decode(value["bytesBase64"].as_str().unwrap_or("")) else {
            responder.respond(empty_response(StatusCode::INTERNAL_SERVER_ERROR));
            return;
        };

        if parsed_range.is_some() && (total_bytes == 0 || offset >= total_bytes) {
            let resp = HttpResponse::builder()
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{total_bytes}"))
                .header("X-Content-Type-Options", "nosniff")
                .header("Cross-Origin-Resource-Policy", "cross-origin")
                .body(Vec::new())
                .unwrap_or_else(|_| empty_response(StatusCode::RANGE_NOT_SATISFIABLE));
            responder.respond(resp);
            return;
        }

        // Per RFC 9110 §15.3.7, non-Range GET requests must receive a full `200 OK`
        // body rather than an unsolicited `206 Partial Content`.
        if parsed_range.is_none()
            && method == Method::GET
            && (bytes.len() as u64) < total_bytes
            && total_bytes <= 20 * 1024 * 1024
        {
            let mut eof = value["eof"].as_bool().unwrap_or(false);
            while !eof && (bytes.len() as u64) < total_bytes {
                let Ok(next) = hub
                    .request(Request::ReadMediaSlice {
                        path: stream.path.clone(),
                        cwd: stream.cwd.clone(),
                        offset: bytes.len() as u64,
                        length: MAX_MEDIA_SLICE_BYTES,
                        host: stream.host.clone(),
                    })
                    .await
                else {
                    responder.respond(empty_response(StatusCode::INTERNAL_SERVER_ERROR));
                    return;
                };
                let Ok(chunk) = STANDARD.decode(next["bytesBase64"].as_str().unwrap_or("")) else {
                    responder.respond(empty_response(StatusCode::INTERNAL_SERVER_ERROR));
                    return;
                };
                if chunk.is_empty() {
                    break;
                }
                bytes.extend_from_slice(&chunk);
                eof = next["eof"].as_bool().unwrap_or(false);
            }
        }

        responder.respond(build_media_response(
            &method,
            parsed_range,
            &media_type,
            total_bytes,
            actual_offset,
            bytes,
        ));
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_http_byte_ranges_and_formats_stream_urls() {
        assert_eq!(
            parse_range_header("bytes=0-1023"),
            Some(ParsedRange::FromStart {
                start: 0,
                end: Some(1023)
            })
        );
        assert_eq!(
            parse_range_header("bytes=4096-"),
            Some(ParsedRange::FromStart {
                start: 4096,
                end: None
            })
        );
        assert_eq!(
            parse_range_header("bytes=-512"),
            Some(ParsedRange::Suffix { length: 512 })
        );
        assert_eq!(parse_range_header("bytes=100-50"), None);
        assert_eq!(parse_range_header("bytes=0-10, 20-30"), None);
        assert_eq!(parse_range_header("items=0-5"), None);

        let id = "0123456789abcdef0123456789abcdef";
        assert_eq!(extract_stream_id(id), Some(id));
        assert_eq!(extract_stream_id(&format!("{id}.localhost")), Some(id));
        assert_eq!(extract_stream_id("short"), None);

        let streams = MediaStreams::default();
        let u1 = streams.register("/att/demo.mp4".into(), String::new(), None);
        let u2 = streams.register("/att/demo.mp4".into(), String::new(), None);
        assert_eq!(u1, u2);
        assert!(u1.ends_with("/media.mp4"));

        let win_url = media_url_for(id, "/att/demo.mp4", true);
        assert!(win_url.starts_with("http://") && win_url.contains(&format!(".{id}.localhost/")));

        let resp = build_media_response(
            &Method::GET,
            Some(ParsedRange::FromStart {
                start: 0,
                end: Some(3),
            }),
            "video/mp4",
            100,
            0,
            vec![1, 2, 3, 4],
        );
        assert_eq!(resp.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            resp.headers()
                .get("Cross-Origin-Resource-Policy")
                .and_then(|v| v.to_str().ok()),
            Some("cross-origin")
        );
        assert_eq!(
            resp.headers()
                .get(header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok()),
            Some("bytes 0-3/100")
        );
    }
}
