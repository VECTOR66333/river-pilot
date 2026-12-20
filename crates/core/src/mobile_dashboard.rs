use std::collections::HashMap;

use anyhow::{Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{client_view, redact, status_board, store::Store};

pub const ROW_LIMIT: usize = 100;
pub const BYTE_LIMIT: usize = 256 * 1024;
pub const OPEN_LIMIT: usize = 1000;

/// What the phone asks along with a dashboard: the open PR URLs it holds
/// from every host, so `settled` can retire the stale ones.
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Args {
    pub open: Vec<String>,
}

/// This host's open PRs and recent history for the phone, plus `settled`:
/// `[url, lastCheckedAt]` for each of `args.open` that this host saw leave
/// the open state, the contract `status_board::stats` gives linked hosts.
pub fn read(store: &Store, args: Args) -> Result<Value> {
    read_for_host(store, None, args)
}

/// Reads a mobile dashboard from `store`, optionally scoped strictly to
/// replicated rows owned by `host_filter` (used for offline personal peer
/// fallback).
pub(crate) fn read_for_host(store: &Store, host_filter: Option<&str>, args: Args) -> Result<Value> {
    let open = normalize_open(args.open)?;
    let settled = status_board::settled(&store.conn, Some(open.as_slice()))?;
    let mut view = json!({"threads": store.threads()?});
    client_view::snapshot(&mut view);
    let threads: HashMap<&str, &Value> = view["threads"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|thread| host_filter.is_none_or(|target| thread["host"].as_str() == Some(target)))
        .filter_map(|thread| thread["id"].as_str().map(|id| (id, thread)))
        .collect();
    let index = store.open_pr_index()?;
    let mut prs = Vec::new();
    let mut total_prs = 0;
    for pr in index["prs"].as_array().into_iter().flatten() {
        let Some(thread) = pr["threadId"].as_str().and_then(|id| threads.get(id)) else {
            continue;
        };
        total_prs += 1;
        if prs.len() < ROW_LIMIT {
            prs.push(format_pr_row(pr, &thread["host"], &thread["title"]));
        }
    }
    let page_host = host_filter.unwrap_or(&store.host);
    let page = status_board::client_page(&store.conn, page_host, ROW_LIMIT)?;
    let history: Vec<Value> = page["events"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|event| {
            let id = event["recordThreadId"].as_str()?;
            let thread = threads.get(id)?;
            Some(format_history_event(
                event,
                id,
                &thread["host"],
                &thread["title"],
            ))
        })
        .collect();
    cap_dashboard_result(
        json!({
            "prs": prs,
            "history": history,
            "settled": settled,
            "totalPRs": total_prs,
            "moreHistory": !page["before"].is_null(),
            "truncated": false,
        }),
        open.len(),
    )
}

pub(crate) fn normalize_open(mut open: Vec<String>) -> Result<Vec<String>> {
    open.sort();
    open.dedup();
    ensure!(
        open.len() <= OPEN_LIMIT,
        "The dashboard call asked to settle {} PR URLs; one call settles at most {OPEN_LIMIT}",
        open.len()
    );
    Ok(open)
}

/// Formats a live `pr_index` (`openOnly: true`) and `status_activity`
/// (`local: true`) reply from a connected personal peer into a mobile
/// dashboard response, keeping only threads positively owned by `peer_host`.
pub(crate) fn format_peer_dashboard(
    peer_host: &str,
    pr_index: &Value,
    status_activity: &Value,
    open_len: usize,
    is_owned: impl Fn(&str) -> bool,
) -> Result<Value> {
    let titles: HashMap<&str, &Value> = pr_index["threads"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let id = row["id"].as_str().filter(|id| is_owned(id))?;
            Some((id, &row["title"]))
        })
        .collect();
    let host_val = json!(peer_host);
    let mut prs = Vec::new();
    let mut total_prs = 0;
    for pr in pr_index["prs"].as_array().into_iter().flatten() {
        let Some(tid) = pr["threadId"].as_str().filter(|tid| is_owned(tid)) else {
            continue;
        };
        if pr["via"]
            .as_str()
            .filter(|via| !via.is_empty())
            .is_some_and(|via| !is_owned(via))
        {
            continue;
        }
        let Some(title) = titles.get(tid) else {
            continue;
        };
        total_prs += 1;
        if prs.len() < ROW_LIMIT {
            prs.push(format_pr_row(pr, &host_val, title));
        }
    }
    let history: Vec<Value> = status_activity["events"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|event| {
            let id = event["recordThreadId"].as_str()?;
            if !is_owned(id) {
                return None;
            }
            let title = event["parts"]
                .as_array()
                .and_then(|parts| {
                    parts
                        .iter()
                        .find(|p| p["kind"] == "thread" && p["threadId"].as_str() == Some(id))
                        .map(|p| &p["title"])
                })
                .or_else(|| titles.get(id).copied())
                .unwrap_or(&Value::Null);
            Some(format_history_event(event, id, &host_val, title))
        })
        .collect();
    let settled = status_activity
        .pointer("/stats/details/settled")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    cap_dashboard_result(
        json!({
            "prs": prs,
            "history": history,
            "settled": settled,
            "totalPRs": total_prs,
            "moreHistory": !status_activity["before"].is_null(),
            "truncated": false,
        }),
        open_len,
    )
}

/// The most checks a dashboard row lists for one pull request.
const PR_ROW_CHECKS: usize = 60;

fn format_pr_row(pr: &Value, thread_host: &Value, thread_title: &Value) -> Value {
    // The phone lists each check and opens a failed one's log; a row stays
    // small, so only the first `PR_ROW_CHECKS` go, failures first.
    let mut checks: Vec<&Value> = pr["checkDetails"]
        .as_array()
        .into_iter()
        .flatten()
        .collect();
    checks.sort_by_key(|check| match check["state"].as_str() {
        Some("failed") => 0,
        Some("pending") => 1,
        _ => 2,
    });
    let checks: Vec<Value> = checks
        .into_iter()
        .take(PR_ROW_CHECKS)
        .map(|check| {
            json!({
                "name": clipped(&check["name"], 200), "state": check["state"],
                "link": check["link"], "required": check["required"],
            })
        })
        .collect();
    json!({
        "checkDetails": checks,
        "id": pr["id"], "url": pr["url"], "number": pr["number"],
        "threadId": pr["threadId"], "threadHost": thread_host, "threadTitle": clipped(thread_title, 240),
        "title": clipped(&pr["title"], 500), "state": pr["state"],
        "isDraft": pr["isDraft"], "checks": pr["checks"],
        "mergeable": if pr["mergeStateStatus"] == "DIRTY" { "CONFLICTING" } else { pr["mergeable"].as_str().unwrap_or("UNKNOWN") },
        "checkUnavailable": pr["error"].as_str().is_some_and(|e| !e.is_empty()),
        "reviewDecision": pr["reviewDecision"], "mergeQueue": pr["mergeQueue"]["state"],
        "autoMerge": pr["autoMerge"].is_object(), "lastCheckedAt": pr["lastCheckedAt"],
    })
}

fn format_history_event(
    event: &Value,
    thread_id: &str,
    thread_host: &Value,
    thread_title: &Value,
) -> Value {
    let text = event["parts"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|part| part["title"].as_str().or(part["label"].as_str()))
        .collect::<Vec<_>>()
        .join(" ");
    let event_id = if matches!(
        event["kind"].as_str(),
        Some("pr_open" | "pr_merge" | "merge")
    ) {
        event["parts"]
            .as_array()
            .and_then(|parts| parts.iter().find_map(|part| part["url"].as_str()))
            .map(|url| {
                json!(format!(
                    "pr:{url}:{}:{}",
                    event["kind"].as_str().unwrap_or_default(),
                    event["at"].as_str().unwrap_or_default()
                ))
            })
            .unwrap_or_else(|| event["id"].clone())
    } else {
        event["id"].clone()
    };
    json!({
        "id": event_id, "threadId": thread_id, "threadHost": thread_host, "threadTitle": clipped(thread_title, 240),
        "at": event["at"], "kind": event["kind"], "text": clipped(&json!(text), 1000),
    })
}

fn cap_dashboard_result(mut result: Value, open_len: usize) -> Result<Value> {
    redact::value(&mut result);
    let mut bytes = serde_json::to_vec(&result)?.len();
    while bytes > BYTE_LIMIT {
        result["truncated"] = json!(true);
        let Some(key) = ["history", "prs"]
            .into_iter()
            .find(|key| result[*key].as_array().is_some_and(|rows| !rows.is_empty()))
        else {
            bail!(
                "The dashboard's {} settled PRs for {} asked URLs take {bytes} bytes, over the {BYTE_LIMIT}-byte response limit",
                result["settled"].as_array().map_or(0, Vec::len),
                open_len
            );
        };
        if key == "history" {
            result["moreHistory"] = json!(true);
        }
        let Some(row) = result[key].as_array_mut().and_then(Vec::pop) else {
            break;
        };
        bytes = bytes.saturating_sub(serde_json::to_vec(&row)?.len());
    }
    Ok(result)
}

fn clipped(value: &Value, limit: usize) -> String {
    let text = value.as_str().unwrap_or_default();
    let redacted = redact::text(text);
    redacted
        .as_deref()
        .unwrap_or(text)
        .chars()
        .take(limit)
        .collect()
}
