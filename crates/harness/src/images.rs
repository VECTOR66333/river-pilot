//! Keeps a request's images within what OpenAI's models take.

use std::io::Cursor;

use anyhow::{Context, Result};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use image::ImageReader;
use serde_json::{Value, json};
use tracing::warn;

use crate::messages::resize_image_base64;

/// OpenAI counts an image in squares of this many pixels a side, and refuses
/// the whole request when one image has more than `MAX_PATCHES` of them.
const PATCH: u32 = 32;
const MAX_PATCHES: u64 = 30_000;

/// `body`, a Responses or Chat Completions request, with each image too large
/// for the API scaled down as the Messages API's are. An image stays in its
/// thread's history, so one too large would otherwise fail every later
/// request. Every other image is sent as it is.
pub(crate) async fn fit(mut body: Value) -> Result<Value> {
    if parts(&mut body).all(|part| url(part).is_none()) {
        return Ok(body);
    }
    // Decoding a large picture takes long enough to hold up other threads' work.
    tokio::task::spawn_blocking(move || {
        parts(&mut body).for_each(fit_part);
        body
    })
    .await
    .context("scaling a request's images")
}

fn parts(body: &mut Value) -> impl Iterator<Item = &mut Value> {
    let list = if body.get("input").is_some() {
        "input"
    } else {
        "messages"
    };
    body.get_mut(list)
        .and_then(Value::as_array_mut)
        .into_iter()
        .flatten()
        .filter_map(|message| message.get_mut("content")?.as_array_mut())
        .flatten()
}

/// The image's URL: the value itself in a Responses part, inside an object in
/// a Chat Completions one.
fn url(part: &mut Value) -> Option<&mut Value> {
    match part["type"].as_str()? {
        "input_image" => part.get_mut("image_url"),
        "image_url" => part.get_mut("image_url")?.get_mut("url"),
        _ => None,
    }
}

fn fit_part(part: &mut Value) {
    let Some(url) = url(part) else { return };
    let Some((_, data)) = url.as_str().and_then(|url| url.split_once(";base64,")) else {
        return;
    };
    if !too_large(data) {
        return;
    }
    match resize_image_base64(data) {
        Ok((media_type, Some(data))) => *url = json!(format!("data:{media_type};base64,{data}")),
        Ok((_, None)) => {}
        Err(error) => {
            warn!(
                error = format!("{error:#}"),
                "an image in the request is too large to send; replacing it with a note"
            );
            let kind = if part["type"] == "input_image" {
                "input_text"
            } else {
                "text"
            };
            *part = json!({
                "type": kind,
                "text": format!("[An image was here, but it could not be sent: {error:#}]"),
            });
        }
    }
}

/// Whether the API would refuse the image. One whose size cannot be read is
/// left for the API to judge.
fn too_large(data: &str) -> bool {
    let Ok(bytes) = STANDARD.decode(data) else {
        return false;
    };
    let Some((width, height)) = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .ok()
        .and_then(|reader| reader.into_dimensions().ok())
    else {
        return false;
    };
    u64::from(width.div_ceil(PATCH)) * u64::from(height.div_ceil(PATCH)) > MAX_PATCHES
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use axum::{Json, Router, extract::State, routing::post};
    use parking_lot::Mutex;
    use tokio::sync::mpsc;

    use super::*;
    use crate::{
        chat::ChatClient,
        item::{Content, Item},
        responses::{
            AuthScheme, Credential, Endpoint, HttpClient, Request, ResponsesClient, RetryPolicy,
        },
    };

    fn data_url(width: u32, height: u32) -> String {
        let mut bytes = Cursor::new(Vec::new());
        image::DynamicImage::new_luma8(width, height)
            .write_to(&mut bytes, image::ImageFormat::Png)
            .unwrap();
        format!(
            "data:image/png;base64,{}",
            STANDARD.encode(bytes.into_inner())
        )
    }

    fn dimensions(url: &str) -> (u32, u32) {
        let (_, data) = url.split_once(";base64,").unwrap();
        ImageReader::new(Cursor::new(STANDARD.decode(data).unwrap()))
            .with_guessed_format()
            .unwrap()
            .into_dimensions()
            .unwrap()
    }

    /// Sends a message with `images` through each client, and returns the
    /// image URLs each one put on the wire.
    async fn sent(images: &[String]) -> [Vec<String>; 2] {
        async fn keep(State(seen): State<Arc<Mutex<Vec<Value>>>>, Json(body): Json<Value>) {
            seen.lock().push(body);
        }
        let seen = Arc::new(Mutex::new(Vec::new()));
        let app = Router::new()
            .route("/v1/responses", post(keep))
            .route("/v1/chat/completions", post(keep))
            .with_state(seen.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let endpoint = Endpoint {
            base_url: format!("http://{address}/v1"),
            auth: AuthScheme::Bearer,
            credential: Credential::Token("key".into()),
        };
        let mut message = Item::user_text("Compare these");
        let Item::Message(inner) = &mut message else {
            unreachable!()
        };
        inner
            .content
            .extend(images.iter().map(|image_url| Content::InputImage {
                image_url: image_url.clone(),
            }));
        let request = Request {
            input: vec![message],
            ..Request::preview("gpt-test", "", String::new())
        };
        let retry = RetryPolicy {
            attempts: 1,
            ..RetryPolicy::default()
        };
        let clients: [Box<dyn ResponsesClient>; 2] = [
            Box::new(HttpClient::new(endpoint.clone(), retry.clone()).unwrap()),
            Box::new(ChatClient::new(endpoint, retry).unwrap()),
        ];
        let mut urls = Vec::new();
        for client in clients {
            let (sink, _events) = mpsc::channel(64);
            // The server answers with no stream: only what it was sent matters.
            let _ = client.stream(&request, sink).await;
            let mut body = seen.lock().remove(0);
            seen.lock().clear();
            urls.push(
                parts(&mut body)
                    .filter_map(|part| Some(url(part)?.as_str().unwrap().to_owned()))
                    .collect(),
            );
        }
        urls.try_into().unwrap()
    }

    #[tokio::test]
    async fn an_image_past_the_patch_limit_is_scaled_down_on_the_wire() {
        // 250 by 120 patches is the limit itself; a row more is past it.
        let (largest, past) = (data_url(8000, 3840), data_url(8000, 3841));
        for urls in sent(&[largest.clone(), past.clone()]).await {
            assert_eq!(urls.len(), 2);
            assert!(urls[0] == largest, "an image within the limit changed");
            assert_eq!(dimensions(&urls[1]), (2000, 960));
            assert!(urls[1].starts_with("data:image/jpeg;base64,"));
        }
    }

    #[tokio::test]
    async fn an_image_whose_size_cannot_be_read_is_left_to_the_api() {
        let odd = ["data:image/heic;base64,AAAA", "https://example.com/a.png"].map(String::from);
        for urls in sent(&odd).await {
            assert_eq!(urls, odd);
        }
    }

    #[tokio::test]
    async fn an_image_that_cannot_be_scaled_down_becomes_a_note() {
        // Only the header is whole, so the size reads and the pixels do not.
        let url = data_url(8000, 3841);
        let cut = url[.."data:image/png;base64,".len() + 64].to_owned();
        for (body, kind) in [
            (
                json!({"input": [{"content": [{"type": "input_image", "image_url": cut}]}]}),
                "input_text",
            ),
            (
                json!({"messages": [{"content": [{"type": "image_url", "image_url": {"url": cut}}]}]}),
                "text",
            ),
        ] {
            let mut body = fit(body).await.unwrap();
            let part = parts(&mut body).next().unwrap();
            assert_eq!(part["type"], kind);
            assert!(
                part["text"]
                    .as_str()
                    .unwrap()
                    .starts_with("[An image was here")
            );
        }
    }
}
