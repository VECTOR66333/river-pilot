//! Core team-sharing primitives: collision-free sidecar config/database,
//! `local_only` flag, rollback-safe `user_version = 6` fence, and [`TeamDirectory`].

pub mod allowlist;
pub mod auth;
#[cfg(test)]
mod auth_dto_tests;
pub mod config;
pub mod db;
pub mod dto;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod turns_allowlist_tests;

use std::{collections::BTreeSet, path::Path, sync::Arc};

use anyhow::{Result, bail};
use river_pilot_harness::tools::BoxFuture;
use serde::{Deserialize, Serialize};

use crate::{app::Core, model::Thread};

pub use self::{allowlist::*, auth::*, config::*, db::*, dto::*};

pub const LOCAL_ONLY_FLAG: &str = "local_only";
pub const EVENT: &str = "river-pilot-team-shares-changed";

pub fn is_local_only_flags(flags: &BTreeSet<String>) -> bool {
    flags.contains(LOCAL_ONLY_FLAG)
}

pub fn is_local_only(thread: &Thread) -> bool {
    is_local_only_flags(&thread.flags)
}

pub fn is_thread_shareable(thread: &Thread) -> bool {
    !crate::artifact_shares::is_thread_blocked_for_sharing(thread)
}

/// Explicit allowlist of `ItemKind` values permitted in external-team
/// transcript projections (`user`, `assistant`). Every other kind (`system`,
/// `peer`, `reasoning`, `tool`, `error`, `approval`, `question`, `compaction`,
/// and any future/unknown kind) is dropped by default.
pub(crate) const EXTERNAL_TEAM_ALLOWED_ITEM_KINDS: &[&str] = &["user", "assistant"];

/// Explicit allowlist of `journal` entry kinds permitted in external-team
/// record projections (`milestone`, `plan`, `brief`, `request_settled`). Every
/// other kind (`settings`, `created`, `worktree`, `workspace`, `setup`,
/// `memory_*`, `commit`, `git`, `forked`, `kill`, `stop_all`, `delivery_error`,
/// `acknowledged`, and any future/unknown kind) is dropped by default.
pub(crate) const EXTERNAL_TEAM_ALLOWED_JOURNAL_KINDS: &[&str] =
    &["milestone", "plan", "brief", "request_settled"];

fn pick_fields(value: &serde_json::Value, fields: &[&str]) -> serde_json::Value {
    let mut out = serde_json::Map::new();
    for field in fields {
        if let Some(v) = value.get(*field) {
            out.insert((*field).to_owned(), v.clone());
        }
    }
    serde_json::Value::Object(out)
}

fn project_array(
    value: Option<&serde_json::Value>,
    project: impl Fn(&serde_json::Value) -> Option<serde_json::Value>,
) -> serde_json::Value {
    serde_json::Value::Array(
        value
            .and_then(serde_json::Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(project)
            .collect(),
    )
}

/// Projects an answer item (`Message::Answer`) using ONLY the user's explicit
/// `selected` choices and free-text `text` from each answered question,
/// omitting generated question framing and `answer.attachments[].path` metadata.
/// Returns `None` for legacy/unstructured answer items that lack structured
/// `message.questions` or have no non-empty answer text/choices.
fn project_external_answer_text(item: &serde_json::Value) -> Option<String> {
    let questions = item.get("message")?.get("questions")?.as_array()?;
    let mut parts: Vec<String> = Vec::new();
    for q in questions {
        let Some(ans) = q.get("answer").and_then(serde_json::Value::as_object) else {
            continue;
        };
        if ans.get("skipped").and_then(serde_json::Value::as_bool) == Some(true) {
            continue;
        }
        let selected: Vec<&str> = ans
            .get("selected")
            .and_then(serde_json::Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect();
        let text = ans
            .get("text")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        match (selected.is_empty(), text.is_empty()) {
            (false, false) => parts.push(format!("{}: {text}", selected.join(", "))),
            (false, true) => parts.push(selected.join(", ")),
            (true, false) => parts.push(text.to_owned()),
            (true, true) => {}
        }
    }
    (!parts.is_empty()).then(|| parts.join("\n"))
}

/// Projects one transcript item for an external-team caller using a strict
/// deny-by-default allowlist of kinds and fields. Unknown or non-allowlisted
/// kinds (and scheduled system/tick/restart notices) return `None`.
/// Saved question answers (`Message::Answer` / `answerTo`) are projected from
/// structured `selected` choices and free-text `text` only (never copying
/// generated `answer_body` JSON or `attachments[].path` metadata).
pub(crate) fn project_external_item(item: &serde_json::Value) -> Option<serde_json::Value> {
    let kind = item["kind"].as_str()?;
    if !EXTERNAL_TEAM_ALLOWED_ITEM_KINDS.contains(&kind) {
        return None;
    }
    if item["scheduled"].as_bool() == Some(true)
        || item
            .get("message")
            .and_then(|m| m.get("type"))
            .and_then(serde_json::Value::as_str)
            == Some("notice")
        || item
            .get("interruptedAt")
            .and_then(serde_json::Value::as_str)
            .is_some()
    {
        return None;
    }
    let is_answer = item
        .get("message")
        .and_then(|m| m.get("type"))
        .and_then(serde_json::Value::as_str)
        == Some("answer")
        || item
            .get("answerTo")
            .and_then(serde_json::Value::as_str)
            .is_some();
    let mut projected = pick_fields(item, &["id", "seq", "kind", "text", "at", "state", "from"]);
    if projected
        .get("from")
        .and_then(serde_json::Value::as_str)
        .is_some_and(|from| !from.starts_with("external:"))
        && let Some(obj) = projected.as_object_mut()
    {
        obj.remove("from");
    }
    if is_answer {
        let clean = project_external_answer_text(item)?;
        if let Some(obj) = projected.as_object_mut() {
            obj.insert("text".to_owned(), serde_json::Value::String(clean));
        }
    }
    Some(projected)
}

/// Projects one journal entry for an external-team caller using a strict
/// deny-by-default allowlist of kinds and fields (never emitting `data`).
/// Unknown or non-allowlisted kinds return `None`.
pub(crate) fn project_external_journal_entry(
    entry: &serde_json::Value,
) -> Option<serde_json::Value> {
    let kind = entry["kind"].as_str()?;
    if !EXTERNAL_TEAM_ALLOWED_JOURNAL_KINDS.contains(&kind) {
        return None;
    }
    Some(pick_fields(entry, &["id", "at", "kind", "text"]))
}

fn project_external_state(raw: &serde_json::Value) -> serde_json::Value {
    let mut out = match pick_fields(
        raw,
        &[
            "threadId",
            "title",
            "status",
            "placement",
            "warp",
            "parent",
            "activeTurn",
            "queuePaused",
            "blockedOnQuestion",
            "compacting",
        ],
    ) {
        serde_json::Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    out.insert(
        "children".to_owned(),
        project_array(raw.get("children"), |child| {
            Some(project_external_state(child))
        }),
    );
    serde_json::Value::Object(out)
}

/// Single deny-by-default serializer/filter for every `read_thread` response
/// (`Records`, `State`, `Transcript`) returned to a `Caller::ExternalTeam`
/// turn — used identically for local reads (`records.rs`) AND remote peer reads
/// (`workflow.rs::filter_remote_read_reply`). Only explicitly allowlisted
/// sections, item/journal kinds, and fields are emitted; unknown or future
/// kinds and owner-private fields (`cwd`, `worktree`, `draft`, `instructions`,
/// `scratchpad`, `workspaces`, `prs`, `evidence`, raw tool outputs,
/// `created`/`worktree`/`settings` journal entries) are dropped automatically.
pub(crate) fn project_external_read_thread(
    view: crate::records::ThreadView,
    raw: &serde_json::Value,
) -> serde_json::Value {
    match view {
        crate::records::ThreadView::Records => {
            let thread = raw
                .get("thread")
                .map(|t| {
                    pick_fields(
                        t,
                        &[
                            "id",
                            "title",
                            "status",
                            "placement",
                            "warp",
                            "parent",
                            "lastUsedAt",
                            "deleted",
                        ],
                    )
                })
                .unwrap_or(serde_json::Value::Null);
            let artifacts = project_array(raw.get("artifacts"), |doc| {
                if doc["trashed"].as_bool() == Some(true) {
                    return None;
                }
                Some(pick_fields(
                    doc,
                    &[
                        "id",
                        "kind",
                        "title",
                        "overview",
                        "plan",
                        "text",
                        "summary",
                        "revision",
                        "state",
                        "todos",
                        "at",
                        "createdAt",
                        "updatedAt",
                    ],
                ))
            });
            let milestones = project_array(raw.get("milestones"), |row| {
                Some(pick_fields(
                    row,
                    &[
                        "id",
                        "title",
                        "kind",
                        "state",
                        "area",
                        "revision",
                        "at",
                        "occurredAt",
                    ],
                ))
            });
            let journal = project_array(raw.get("journal"), project_external_journal_entry);
            let project_need = |need: &serde_json::Value| {
                Some(pick_fields(
                    need,
                    &[
                        "id",
                        "kind",
                        "title",
                        "question",
                        "blockedOn",
                        "context",
                        "options",
                        "priority",
                        "status",
                    ],
                ))
            };
            let needs_human = project_array(raw.get("needsHuman"), project_need);
            let resolved_needs = project_array(raw.get("resolvedNeeds"), project_need);
            serde_json::json!({
                "thread": thread,
                "artifacts": artifacts,
                "milestones": milestones,
                "journal": journal,
                "needsHuman": needs_human,
                "resolvedNeeds": resolved_needs,
                "workspaces": [],
                "prs": [],
            })
        }
        crate::records::ThreadView::State => project_external_state(raw),
        crate::records::ThreadView::Transcript => {
            let mut out = match pick_fields(raw, &["threadId", "before"]) {
                serde_json::Value::Object(map) => map,
                _ => serde_json::Map::new(),
            };
            out.insert(
                "items".to_owned(),
                project_array(raw.get("items"), project_external_item),
            );
            serde_json::Value::Object(out)
        }
    }
}

pub fn preflight_share_thread(thread: &Thread) -> Result<()> {
    if thread.deleted {
        bail!("Deleted threads cannot be shared with a team");
    }
    if thread.memory_agent {
        bail!("The memory agent thread cannot be shared with a team");
    }
    if thread.published.is_some() {
        bail!("Team conversations cannot be shared with a team");
    }
    if thread.remote.is_some() {
        bail!("Remote threads cannot be shared with a team");
    }
    if is_local_only(thread) {
        bail!("Local-only threads cannot be shared with a team");
    }
    if crate::artifact_shares::is_thread_blocked_for_sharing(thread) {
        bail!("Private or restricted threads cannot be shared with a team");
    }
    Ok(())
}

/// Full share preflight checking thread flags AND personal-memory consent
/// (`store.memory_withheld`): refuses exposing histories that already consumed
/// personal memory without explicit `memory_shared` consent.
pub fn preflight_share_thread_with_store(
    store: &crate::store::Store,
    thread: &Thread,
) -> Result<()> {
    preflight_share_thread(thread)?;
    if store.memory_withheld(&thread.id)? {
        bail!(
            "Thread history already includes personal memory; allow sharing its memory before sharing with a team"
        );
    }
    Ok(())
}

/// Cancels any unsettled `Caller::ExternalTeam` requests bound to `share_id`
/// in `threads.sqlite` and unconditionally revokes `share_id` in the sidecar.
pub fn revoke_share_and_cancel_requests(
    root: &Path,
    store: &mut crate::store::Store,
    share_id: &str,
) -> Result<Option<ShareRevocation>> {
    let _ = store.cancel_external_team_requests_for_share(share_id)?;
    match TeamSharingDb::open_if_exists(root)? {
        Some(mut db) => db.revoke_share(share_id),
        None => Ok(None),
    }
}

pub fn filter_shareable_warp_threads(threads: Vec<Thread>) -> Vec<Thread> {
    threads.into_iter().filter(is_thread_shareable).collect()
}

/// Production SQL for the non-quiescent external-team fence check
/// (uses the `requests_external_team_resumable` partial index).
///
/// Structural complement: fences at `user_version = 6` whenever ANY thread's
/// current request (`r.id = t.requestId`) is an external-team row whose
/// `outcome` is not `'replied'`/`'retired'` AND the thread is NOT cleanly
/// quiescent (`status <> 'idle'`, `interruptedByAll = 1`, `stoppedByAll = 1`,
/// or `failedOn IS NOT NULL`, regardless of placement). Covers `running`,
/// `waiting`, `disconnected`, `failed`, Stop All Threads, and retire/restore
/// without enumerating individual paths, while never falsely fencing unrelated
/// local turns after `t.requestId` moves on.
pub(crate) const RESUMABLE_EXTERNAL_TEAM_FENCE_SQL: &str = "SELECT EXISTS(
    SELECT 1 FROM requests r
    JOIN threads t ON t.id = r.thread_id
    WHERE json_extract(r.body,'$.externalTeamCaller') IS NOT NULL
      AND COALESCE(json_extract(r.body,'$.outcome'),'') NOT IN ('replied','retired')
      AND r.id = json_extract(t.body,'$.requestId')
      AND (
          COALESCE(json_extract(t.body,'$.status'),'') NOT IN ('idle','killed')
          OR COALESCE(json_extract(t.body,'$.interruptedByAll'),0) = 1
          OR COALESCE(json_extract(t.body,'$.stoppedByAll'),0) = 1
          OR json_extract(t.body,'$.failedOn') IS NOT NULL
      )
)";

/// Production SQL for the `local_only` thread fence check when `purged_threads`
/// is present (uses the `threads_flagged` partial index).
pub(crate) const LOCAL_ONLY_THREAD_FENCE_SQL: &str = "SELECT EXISTS(
    SELECT 1 FROM threads
    WHERE json_type(body,'$.flags')='array'
      AND json_array_length(body,'$.flags')>0
      AND EXISTS(
          SELECT 1 FROM json_each(json_extract(body,'$.flags'))
          WHERE value = ?1
      )
      AND NOT (
          json_extract(body,'$.deleted')=1
          AND id IN (SELECT thread_id FROM purged_threads)
      )
)";

/// Returns `true` if `share` currently covers `thread` (directly or via its warp).
pub fn share_covers_thread(share: &TeamShare, thread: &Thread) -> bool {
    match share.target_kind {
        ShareTargetKind::Thread => share.target_id == thread.id,
        ShareTargetKind::Warp => thread.warp.as_deref() == Some(share.target_id.as_str()),
    }
}

/// Single structural execution choke point invoked by `Agent::admit_turn`
/// (every turn start: `action::send`, `Agent::start_admitted` peer/delegation
/// wakes, `sleep::resume_persistent`, `RequestOrigin::Resume`, Stop-All resume)
/// and `RiverPilotHost::tool_unavailable` (every tool start).
///
/// Re-checks live authorization for:
/// - `request_id` (when provided and external-team, plus `thread.request_id` if
///   `request_id` is a `resume = true` recovery row), AND
/// - every currently active external-team request carried by `thread_id` (such
///   as a delegating/waiting turn woken by a peer event, or an active external
///   request carried across a persistent-thread restart notice).
///
/// For threads with no external-team requests returns `Ok(true)` with zero
/// sidecar I/O. If any external request is unauthorized (canceled, sharing
/// turned off, thread blocked/`local_only`, share revoked/missing/paused/Read-
/// only, target uncovered, or peer removed from ACL), atomically settles the
/// unauthorized external work as `'canceled'` (clearing thread resumability
/// only when `threads.requestId` matches) and returns `Ok(false)`.
pub fn authorize_external_team_turn(
    root: &Path,
    config: &TeamSharingConfig,
    store: &mut crate::store::Store,
    thread_id: &str,
    request_id: Option<&str>,
) -> Result<bool> {
    let thread = store.thread(thread_id)?;
    let mut to_check: Vec<crate::delegation::ExternalTeamRequestMeta> = Vec::new();
    let mut request_is_external = false;
    let mut request_is_restart_notice = false;
    if let Some(rid) = request_id {
        if let Some(meta) = store.external_team_caller_for_request(thread_id, rid)? {
            request_is_external = true;
            to_check.push(meta);
        } else if store.queued_is_restart_notice(thread_id, rid)? {
            request_is_restart_notice = true;
        }
    } else if thread.status.busy()
        && !thread.peer_only
        && let Some(current_rid) = thread.request_id.as_deref()
        && let Some(meta) = store.external_team_caller_for_request(thread_id, current_rid)?
        && !matches!(meta.outcome.as_deref(), Some("replied" | "retired"))
    {
        // Key tool-gate & busy peer-wake checks off the running turn's own
        // unfinished/canceled `requestId` (ignoring finished `replied`/`retired`
        // rows and `peer_only` wakes so later owner wakes are never affected),
        // keeping repeated tool calls blocked until the canceled turn ends.
        request_is_external = true;
        to_check.push(meta);
    }
    let current_is_non_external = request_id.is_none()
        && !request_is_external
        && (thread.peer_only
            || thread.request_id.as_deref().is_some_and(|rid| {
                match store.external_team_caller_for_request(thread_id, rid) {
                    Ok(None) => true,
                    Ok(Some(meta)) => {
                        matches!(meta.outcome.as_deref(), Some("replied" | "retired"))
                    }
                    Err(_) => false,
                }
            }));
    for meta in store.active_external_team_requests(thread_id)? {
        if !to_check.iter().any(|existing| existing.id == meta.id) {
            to_check.push(meta);
        }
    }
    if let Some(meta) = store.interrupted_external_team_request(thread_id)?
        && !to_check.iter().any(|existing| existing.id == meta.id)
    {
        to_check.push(meta);
    }
    if to_check.is_empty() {
        return Ok(true);
    }

    let db = if config.iroh_enabled != Some(false) {
        TeamSharingDb::open_if_exists_read_only(root)?
    } else {
        None
    };

    let mut unauthorized_ids: Vec<String> = Vec::new();
    let mut cancel_current_too = false;
    for meta in &to_check {
        let ok = meta.outcome.as_deref() != Some("canceled")
            && match db.as_ref() {
                Some(db) => {
                    let caller = auth::ExternalCallerIdentity::from_stored_caller(&meta.caller);
                    auth::evaluate_share_access(
                        store,
                        db,
                        config,
                        auth::ShareAccessRequest {
                            caller: &caller,
                            share_id: &meta.caller.share_id,
                            target_thread_id: thread_id,
                            mode: auth::ExternalAccessMode::Write,
                            min_share_set_version: None,
                        },
                    )?
                    .is_ok()
                }
                None => false,
            };
        if !ok {
            unauthorized_ids.push(meta.id.clone());
            if meta.resume {
                cancel_current_too = true;
            }
        }
    }
    if unauthorized_ids.is_empty() {
        return Ok(true);
    }
    if cancel_current_too
        && let Some(current_rid) = thread.request_id.as_deref()
        && !unauthorized_ids.iter().any(|id| id == current_rid)
        && store
            .external_team_caller_for_request(thread_id, current_rid)?
            .is_some()
    {
        unauthorized_ids.push(current_rid.to_owned());
    }
    // Only refuse the turn when THIS turn's own request is unauthorized (an
    // external request, a restart notice carrying revoked external work, or a
    // wake/tool check on an external turn). If an unrelated human message or
    // human turn merely carried a stale external row, we cleaned up the stale
    // row above and let the human's own work proceed without stranding it!
    let refuse_this_turn = match request_id {
        Some(rid) => {
            (request_is_external && unauthorized_ids.iter().any(|id| id == rid))
                || request_is_restart_notice
        }
        None => !current_is_non_external,
    };
    let was_paused = thread.queue_paused;
    for rid in &unauthorized_ids {
        store.cancel_external_team_request_by_id(thread_id, rid)?;
    }
    if !refuse_this_turn && !was_paused {
        // An owner turn/steer took over while writes were paused or revoked on
        // a persistent external turn: preserve the owner's unpaused queue state
        // so the owner's turn and subsequent ticks/messages stay unblocked!
        let mut refreshed = store.thread(thread_id)?;
        if refreshed.queue_paused {
            refreshed.queue_paused = false;
            store.save_thread(&refreshed)?;
        }
    }
    if refuse_this_turn
        && request_is_restart_notice
        && let Some(rid) = request_id
    {
        store.drop_queued_restart_notice(thread_id, rid)?;
    }
    Ok(!refuse_this_turn)
}

/// Convenience wrapper over [`authorize_external_team_turn`] for a single known
/// request ID.
pub fn authorize_external_team_request(
    root: &Path,
    config: &TeamSharingConfig,
    store: &mut crate::store::Store,
    thread_id: &str,
    request_id: &str,
) -> Result<bool> {
    authorize_external_team_turn(root, config, store, thread_id, Some(request_id))
}

/// Convenience wrapper over [`authorize_external_team_turn`] for thread-level
/// resume paths (`RequestOrigin::Resume`, Stop All Resume): re-checks live
/// authorization on `thread.request_id` and any carried active external work.
pub fn authorize_external_team_thread_resume(
    root: &Path,
    config: &TeamSharingConfig,
    store: &mut crate::store::Store,
    thread_id: &str,
) -> Result<bool> {
    let req_id = store.thread(thread_id)?.request_id;
    authorize_external_team_turn(root, config, store, thread_id, req_id.as_deref())
}

/// Returns `6` while any unsettled `Caller::ExternalTeam` row exists in
/// `requests`, any non-quiescent current external-team request exists, or any
/// non-purged thread / peer-outbox row persists the core `local_only` flag;
/// else `2`.
pub(crate) fn external_caller_fence(conn: &rusqlite::Connection) -> Result<i64> {
    let has_requests: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='requests')",
        [],
        |row| row.get(0),
    )?;
    let has_threads: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='threads')",
        [],
        |row| row.get(0),
    )?;
    if has_requests {
        let has_ext: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM requests WHERE json_extract(body,'$.caller.kind')='external_team')",
            [],
            |row| row.get(0),
        )?;
        if has_ext {
            return Ok(6);
        }
        if has_threads {
            let has_resumable_ext: bool =
                conn.query_row(RESUMABLE_EXTERNAL_TEAM_FENCE_SQL, [], |row| row.get(0))?;
            if has_resumable_ext {
                return Ok(6);
            }
        }
    }
    if has_threads {
        let has_purged: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='purged_threads')",
            [],
            |row| row.get(0),
        )?;
        let has_local_only: bool = if has_purged {
            conn.query_row(LOCAL_ONLY_THREAD_FENCE_SQL, [LOCAL_ONLY_FLAG], |row| {
                row.get(0)
            })?
        } else {
            conn.query_row(
                "SELECT EXISTS(
                    SELECT 1 FROM threads
                    WHERE json_type(body,'$.flags')='array'
                      AND json_array_length(body,'$.flags')>0
                      AND EXISTS(
                          SELECT 1 FROM json_each(json_extract(body,'$.flags'))
                          WHERE value = ?1
                      )
                )",
                [LOCAL_ONLY_FLAG],
                |row| row.get(0),
            )?
        };
        if has_local_only {
            return Ok(6);
        }
    }
    let has_outbox: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='peer_outbox')",
        [],
        |row| row.get(0),
    )?;
    if has_outbox {
        let has_local_only_outbox: bool = conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM peer_outbox
                WHERE json_type(body,'$.sourceFlags')='array'
                  AND json_array_length(body,'$.sourceFlags')>0
                  AND EXISTS(
                      SELECT 1 FROM json_each(json_extract(body,'$.sourceFlags'))
                      WHERE value = ?1
                  )
            )",
            [LOCAL_ONLY_FLAG],
            |row| row.get(0),
        )?;
        if has_local_only_outbox {
            return Ok(6);
        }
    }
    Ok(2)
}

pub(crate) fn on_clear_local_history(root: &Path, keep_host_identity: bool) -> Result<()> {
    if !keep_host_identity {
        return db::remove_sidecars(root);
    }
    match TeamSharingDb::open_if_exists(root)? {
        Some(mut db) => db.clear_history_preserving_identity(),
        None => db::remove_sidecars(root),
    }
}

pub(crate) fn on_thread_purged(root: &Path, thread_id: &str) -> Result<()> {
    if let Some(mut db) = TeamSharingDb::open_if_exists(root)? {
        db.purge_thread(thread_id)?;
    }
    Ok(())
}

pub(crate) fn on_thread_blocked(root: &Path, thread_id: &str) -> Result<()> {
    if let Some(mut db) = TeamSharingDb::open_if_exists(root)? {
        let _ = db.revoke_by_target(ShareTargetKind::Thread, thread_id)?;
    }
    Ok(())
}

/// Affected threads and exact `(thread_id, revoked_request_id)` pairs for
/// actively running external-team turns so async callers emit queue updates
/// and stop ONLY the specific revoked external turn — never an owner turn or
/// an unrelated still-authorized thread-share turn.
#[derive(Default)]
pub(crate) struct RevokedExternalTurns {
    pub affected_threads: Vec<String>,
    pub running_external: Vec<(String, String)>,
}

impl RevokedExternalTurns {
    pub(crate) fn extend(&mut self, other: Self) {
        self.affected_threads.extend(other.affected_threads);
        self.running_external.extend(other.running_external);
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.affected_threads.is_empty() && self.running_external.is_empty()
    }
}

/// Revokes any `ShareTargetKind::Warp` share for `warp_id`, cancels all
/// unsettled `Caller::ExternalTeam` requests bound to that share, and reports
/// affected threads plus exact `(thread_id, request_id)` pairs whose currently
/// running external-team turn belongs to THIS deleted warp share.
pub(crate) fn on_warp_deleted(
    root: &Path,
    store: &mut crate::store::Store,
    warp_id: &str,
) -> Result<RevokedExternalTurns> {
    let Some(mut db) = TeamSharingDb::open_if_exists(root)? else {
        return Ok(RevokedExternalTurns::default());
    };
    let Some(share) = db.get_share_by_target(ShareTargetKind::Warp, warp_id)? else {
        return Ok(RevokedExternalTurns::default());
    };
    let pairs: Vec<(String, String)> = store
        .conn
        .prepare(
            "SELECT thread_id, id FROM requests
             WHERE (json_extract(body,'$.caller.kind')='external_team'
                    AND json_extract(body,'$.caller.shareId')=?1)
                OR (json_extract(body,'$.externalTeamCaller.shareId')=?1
                    AND COALESCE(json_extract(body,'$.outcome'),'') NOT IN ('canceled','replied','retired'))",
        )?
        .query_map([&share.id], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    let mut affected_set = BTreeSet::new();
    let mut running_external = Vec::new();
    for (tid, rid) in &pairs {
        affected_set.insert(tid.clone());
        let matches_running = store
            .find_thread(tid)?
            .is_some_and(|t| t.request_id.as_deref() == Some(rid.as_str()))
            && store.is_running_external_team_turn(tid)?;
        if matches_running {
            running_external.push((tid.clone(), rid.clone()));
        }
    }
    let _ = store.cancel_external_team_requests_for_share(&share.id)?;
    let _ = db.revoke_share(&share.id)?;
    Ok(RevokedExternalTurns {
        affected_threads: affected_set.into_iter().collect(),
        running_external,
    })
}

/// Emits queue updates for affected threads and stops each still-running
/// revoked external-team turn (re-checking the exact revoked `request_id`
/// under the delivery lock so neither an owner turn nor an unrelated
/// still-authorized external turn is ever stopped).
pub(crate) async fn finish_revoked_external_turns(core: &Core, revoked: &RevokedExternalTurns) {
    for tid in &revoked.affected_threads {
        let _ = crate::queue::emit(core, tid);
    }
    for (tid, revoked_rid) in &revoked.running_external {
        let _guard = match core.state.agent.lock_delivery(tid).await {
            Ok(guard) => guard,
            Err(error) => {
                tracing::warn!(
                    thread = %tid,
                    request = %revoked_rid,
                    error = %format!("{error:#}"),
                    "acquiring delivery lock to stop revoked external team turn"
                );
                continue;
            }
        };
        let still_same_external = {
            let store = core.state.store.lock();
            store
                .find_thread(tid)
                .ok()
                .flatten()
                .is_some_and(|t| t.request_id.as_deref() == Some(revoked_rid.as_str()))
                && store.is_running_external_team_turn(tid).unwrap_or(false)
        };
        if !still_same_external {
            continue;
        }
        if let Err(error) = core.state.agent.stop(core, tid).await {
            tracing::warn!(
                thread = %tid,
                request = %revoked_rid,
                error = %format!("{error:#}"),
                "stopping revoked external team turn"
            );
        }
    }
}

/// Parameters for [`enqueue_external_turn`].
pub struct ExternalTurnInput<'a> {
    pub caller: &'a ExternalCallerIdentity,
    pub share_id: &'a str,
    pub thread_id: &'a str,
    pub external_request_id: &'a str,
    pub kind: ExternalContextKind,
    pub text: &'a str,
    pub min_share_set_version: Option<i64>,
}

/// Snapshot of workspace paths and Git repositories covered by an active or
/// revoked team share or historical `external_team` request, collected off the
/// store lock for sidecar I/O and evaluated via `spawn_blocking`.
///
/// Trust boundary: `EXTERNAL_TEAM_ALLOWED_TOOLS` is currently strictly
/// read-only, so external turns cannot mutate workspace files yet. Structural
/// entry-point persistence of mutated checkouts (recorded once at external
/// write admission, surviving delete/purge/unwarp/reset/snapshot-restore) lands
/// in PR 2b-3a′ alongside external write tools and Landlock/Seatbelt `.git/`
/// write confinement.
#[derive(Debug, Clone)]
pub(crate) enum SandboxedGitCheck {
    Never,
    Always,
    Targets(Vec<SandboxedGitTarget>),
}

#[derive(Debug, Clone)]
pub(crate) struct SandboxedGitTarget {
    thread_id: String,
    cwds: Vec<String>,
    repositories: Vec<String>,
}

/// SQL query backed strictly by disjoint covering partial indexes
/// (`requests_external_team_caller_thread`, `requests_external_team_resumable`,
/// and `requests_external_team_finished_thread` — zero full-table scan of
/// `requests` when no external turns exist).
pub(crate) const EXTERNAL_TEAM_HISTORY_THREADS_SQL: &str = "
    SELECT thread_id FROM requests WHERE json_extract(body,'$.caller.kind')='external_team'
    UNION
    SELECT thread_id FROM requests WHERE json_extract(body,'$.externalTeamCaller') IS NOT NULL AND COALESCE(json_extract(body,'$.outcome'),'') NOT IN ('replied','retired')
    UNION
    SELECT thread_id FROM requests WHERE json_extract(body,'$.externalTeamCaller') IS NOT NULL AND COALESCE(json_extract(body,'$.outcome'),'') IN ('replied','retired')
";

type RevokedTarget = (ShareTargetKind, String);

/// Loads [`SandboxedGitCheck`] without opening `team-sharing.sqlite` while
/// holding `store.lock()`:
/// 1. Reads active shares and revoked share targets from `team-sharing.sqlite`
///    in `spawn_blocking`.
/// 2. Briefly acquires `store.lock()` to query the disjoint covering partial
///    indexes on `requests` and collect all historical `workspaces` bindings
///    (`cwd` + `repository`) for every covered thread so rebinding a shared
///    thread from repo A to repo B never un-sandboxes repo A.
pub(crate) async fn load_sandboxed_git_check(
    root: &Path,
    store: &crate::store_lock::StoreLock,
) -> SandboxedGitCheck {
    let root_owned = root.to_path_buf();
    let sidecar =
        tokio::task::spawn_blocking(move || -> Result<(Vec<TeamShare>, Vec<RevokedTarget>)> {
            let Some(db) = TeamSharingDb::open_if_exists_read_only(&root_owned)? else {
                return Ok((Vec::new(), Vec::new()));
            };
            Ok((db.list_shares()?, db.list_revoked_targets()?))
        })
        .await;
    let (shares, revoked) = match sidecar {
        Ok(Ok(data)) => data,
        Ok(Err(err)) => {
            tracing::warn!(error = %format!("{err:#}"), "reading team-sharing sidecar failed; failing closed to sandboxed git inspection");
            return SandboxedGitCheck::Always;
        }
        Err(err) => {
            tracing::warn!(error = %err, "team-sharing sidecar task panicked; failing closed to sandboxed git inspection");
            return SandboxedGitCheck::Always;
        }
    };
    let store = store.lock();
    collect_sandboxed_git_check(&store, &shares, &revoked)
}

fn collect_sandboxed_git_check(
    store: &crate::store::Store,
    shares: &[TeamShare],
    revoked: &[RevokedTarget],
) -> SandboxedGitCheck {
    let ext_threads: BTreeSet<String> = match store.conn.prepare(EXTERNAL_TEAM_HISTORY_THREADS_SQL)
    {
        Ok(mut stmt) => match stmt.query_map([], |row| row.get::<_, String>(0)) {
            Ok(rows) => match rows.collect::<rusqlite::Result<BTreeSet<_>>>() {
                Ok(set) => set,
                Err(_) => return SandboxedGitCheck::Always,
            },
            Err(_) => return SandboxedGitCheck::Always,
        },
        Err(_) => return SandboxedGitCheck::Always,
    };
    if ext_threads.is_empty() && shares.is_empty() && revoked.is_empty() {
        return SandboxedGitCheck::Never;
    }
    let Ok(all_threads) = store.threads() else {
        return SandboxedGitCheck::Always;
    };
    let parents: std::collections::HashMap<&str, Option<&str>> = all_threads
        .iter()
        .map(|t| (t.id.as_str(), t.parent.as_deref()))
        .collect();
    let has_ancestor = |start_id: &str, target_id: &str| {
        let mut cur = parents.get(start_id).copied().flatten();
        let mut seen = BTreeSet::new();
        seen.insert(start_id);
        while let Some(parent_id) = cur {
            if parent_id == target_id {
                return true;
            }
            if !seen.insert(parent_id) {
                break;
            }
            cur = parents.get(parent_id).copied().flatten();
        }
        false
    };
    let mut covered_ids: BTreeSet<String> = ext_threads;
    let mut targets = Vec::new();
    for candidate in &all_threads {
        let covered = covered_ids.contains(&candidate.id)
            || shares.iter().any(|share| match share.target_kind {
                ShareTargetKind::Thread => {
                    candidate.id == share.target_id || has_ancestor(&candidate.id, &share.target_id)
                }
                ShareTargetKind::Warp => {
                    candidate.warp.as_deref() == Some(share.target_id.as_str())
                }
            })
            || revoked.iter().any(|(kind, tid)| match kind {
                ShareTargetKind::Thread => candidate.id == *tid || has_ancestor(&candidate.id, tid),
                ShareTargetKind::Warp => candidate.warp.as_deref() == Some(tid.as_str()),
            });
        if covered {
            covered_ids.remove(&candidate.id);
            let (mut cwds, repositories) = all_thread_workspaces(store, &candidate.id);
            if !candidate.cwd.is_empty() && !cwds.contains(&candidate.cwd) {
                cwds.push(candidate.cwd.clone());
            }
            targets.push(SandboxedGitTarget {
                thread_id: candidate.id.clone(),
                cwds,
                repositories,
            });
        }
    }
    for remaining_tid in covered_ids {
        let (cwds, repositories) = all_thread_workspaces(store, &remaining_tid);
        if !cwds.is_empty() || !repositories.is_empty() {
            targets.push(SandboxedGitTarget {
                thread_id: remaining_tid,
                cwds,
                repositories,
            });
        }
    }
    if targets.is_empty() {
        SandboxedGitCheck::Never
    } else {
        SandboxedGitCheck::Targets(targets)
    }
}

fn normalize_git_path(raw: &str) -> std::path::PathBuf {
    let expanded = crate::machine::expand_home(raw);
    let path =
        std::fs::canonicalize(&expanded).unwrap_or_else(|_| std::path::PathBuf::from(expanded));
    river_pilot_installer::ipc::strip_windows_verbatim(path)
}

impl SandboxedGitCheck {
    /// Returns `true` when this check cannot fast-path to `Never` (so initial
    /// `rev-parse` probes should also pass `SANDBOXED_GIT_ENVS`).
    pub(crate) fn may_require_sandbox(&self) -> bool {
        !matches!(self, Self::Never)
    }

    /// Runs [`Self::matches`] off async worker threads (via `spawn_blocking`)
    /// when filesystem canonicalization is needed.
    pub(crate) async fn matches_async(
        &self,
        thread_id: Option<&str>,
        cwd: &str,
        live_repo: Option<&str>,
    ) -> bool {
        match self {
            Self::Never => false,
            Self::Always => true,
            Self::Targets(_) => {
                let policy = self.clone();
                let tid = thread_id.map(str::to_owned);
                let cwd = cwd.to_owned();
                let repo = live_repo.map(str::to_owned);
                tokio::task::spawn_blocking(move || {
                    policy.matches(tid.as_deref(), &cwd, repo.as_deref())
                })
                .await
                .unwrap_or(true)
            }
        }
    }

    /// Evaluates outside the store lock whether inspecting `cwd` (and optional
    /// live `git_common_dir` / `thread_id`) must disable repository Git helpers.
    /// Expands leading `~`, canonicalizes, and strips Windows verbatim prefixes
    /// before matching across every historical workspace binding and live or
    /// on-disk `--git-common-dir` (walking ancestor directories).
    pub(crate) fn matches(
        &self,
        thread_id: Option<&str>,
        cwd: &str,
        live_repo: Option<&str>,
    ) -> bool {
        let targets = match self {
            Self::Never => return false,
            Self::Always => return true,
            Self::Targets(targets) => targets,
        };
        let target_cwd = normalize_git_path(cwd);
        let target_repo = live_repo
            .filter(|r| !r.is_empty())
            .map(normalize_git_path)
            .or_else(|| {
                git_common_dir_on_disk(&target_cwd)
                    .map(river_pilot_installer::ipc::strip_windows_verbatim)
            });
        for item in targets {
            if thread_id.is_some_and(|tid| item.thread_id == tid) {
                return true;
            }
            for raw_cwd in &item.cwds {
                let cand_cwd = normalize_git_path(raw_cwd);
                if cand_cwd == target_cwd
                    || cand_cwd.starts_with(&target_cwd)
                    || target_cwd.starts_with(&cand_cwd)
                {
                    return true;
                }
                if let Some(ref repo) = target_repo
                    && git_common_dir_on_disk(&cand_cwd)
                        .map(river_pilot_installer::ipc::strip_windows_verbatim)
                        .as_ref()
                        == Some(repo)
                {
                    return true;
                }
            }
            if let Some(ref repo) = target_repo
                && item
                    .repositories
                    .iter()
                    .any(|cand_repo| normalize_git_path(cand_repo) == *repo)
            {
                return true;
            }
        }
        false
    }
}

/// Resolves a checkout's Git common directory directly from `.git` on disk by
/// walking `cwd` and its ancestor directories (handling regular `.git/`
/// directories, linked worktree `.git` files, and subdirectories such as
/// `/repo/src`) when no `workspaces.repository` value is stored yet.
fn git_common_dir_on_disk(cwd: &Path) -> Option<std::path::PathBuf> {
    for dir in cwd.ancestors() {
        let dot_git = dir.join(".git");
        if dot_git.is_dir() {
            return std::fs::canonicalize(&dot_git).ok();
        }
        let Ok(text) = std::fs::read_to_string(&dot_git) else {
            continue;
        };
        let Some(rel) = text.lines().next().and_then(|l| l.strip_prefix("gitdir:")) else {
            continue;
        };
        let rel = rel.trim();
        let git_dir = if Path::new(rel).is_absolute() {
            std::path::PathBuf::from(rel)
        } else {
            dir.join(rel)
        };
        let common_file = git_dir.join("commondir");
        let resolved = if let Ok(common_rel) = std::fs::read_to_string(&common_file) {
            let common_rel = common_rel.trim();
            if Path::new(common_rel).is_absolute() {
                std::path::PathBuf::from(common_rel)
            } else {
                git_dir.join(common_rel)
            }
        } else {
            git_dir
        };
        if let Ok(canon) = std::fs::canonicalize(&resolved) {
            return Some(canon);
        }
    }
    None
}

fn all_thread_workspaces(
    store: &crate::store::Store,
    thread_id: &str,
) -> (Vec<String>, Vec<String>) {
    let mut cwds = BTreeSet::new();
    let mut repos = BTreeSet::new();
    if let Ok(mut stmt) = store.conn.prepare(
        "SELECT json_extract(body,'$.cwd'), json_extract(body,'$.repository')
         FROM workspaces WHERE thread_id=?1",
    ) && let Ok(rows) = stmt.query_map([thread_id], |row| {
        Ok((
            row.get::<_, Option<String>>(0)?,
            row.get::<_, Option<String>>(1)?,
        ))
    }) {
        for (cwd, repo) in rows.flatten() {
            if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
                cwds.insert(cwd);
            }
            if let Some(repo) = repo.filter(|r| !r.is_empty()) {
                repos.insert(repo);
            }
        }
    }
    (cwds.into_iter().collect(), repos.into_iter().collect())
}

/// Derives a deterministic RFC 4122 UUID scoped strictly to
/// `(peer_id, share_id, thread_id, external_request_id)` so retries from the
/// same authenticated caller deduplicate idempotently without colliding across
/// callers, shares, or target threads.
fn external_turn_request_uuid(
    peer_id: &str,
    share_id: &str,
    thread_id: &str,
    external_request_id: &str,
) -> String {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    for part in [
        "river-pilot-ext-turn-v1",
        peer_id,
        share_id,
        thread_id,
        external_request_id,
    ] {
        hasher.update((part.len() as u64).to_be_bytes());
        hasher.update(part.as_bytes());
    }
    let digest = hasher.finalize();
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    uuid::Uuid::from_bytes(bytes).to_string()
}

/// Maximum raw UTF-8 byte length accepted for a single external teammate
/// request or message in [`enqueue_external_turn`] (well below the 256 KiB
/// wire frame cap so one peer cannot bloat persisted thread queues).
pub const EXTERNAL_TURN_TEXT_MAX_BYTES: usize = 64 * 1024;

/// Authorized, queued ingress for an external teammate's `warp(op="send", kind="request")`
/// or `kind="message"`.
///
/// Always checks [`evaluate_share_access`] in `Write` mode inside `store.lock()`,
/// frames the body with [`frame_external_context`], deduplicates retries by
/// `(caller.peer_id, share_id, thread_id, external_request_id)` (returning the
/// existing ID for identical retries and rejecting conflicting payloads),
/// queues strictly with `Delivery::Queue` (never `Delivery::Steer`), and
/// advances the queue at turn boundaries.
pub fn enqueue_external_turn(
    core: &Core,
    input: ExternalTurnInput<'_>,
) -> Result<AuthOutcome<String>> {
    if !matches!(
        input.kind,
        ExternalContextKind::Request | ExternalContextKind::Message
    ) {
        bail!("External turn kind must be request or message");
    }
    if input.external_request_id.trim().is_empty() {
        bail!("External team request ID must not be empty");
    }
    if input.text.trim().is_empty() {
        bail!("External team message must not be empty");
    }
    if input.text.len() > EXTERNAL_TURN_TEXT_MAX_BYTES {
        bail!(
            "External team message exceeds maximum size of {} bytes",
            EXTERNAL_TURN_TEXT_MAX_BYTES
        );
    }
    let epochs = core.state.agent.epochs(input.thread_id);
    let config = core.state.config.lock().team_sharing;
    if config.iroh_enabled == Some(false) {
        return Ok(Err(AuthDenyReason::SharingOff));
    }
    let Some(db) = TeamSharingDb::open_if_exists_read_only(&core.state.root)? else {
        return Ok(Err(AuthDenyReason::ShareNotFound));
    };
    let request_uuid = external_turn_request_uuid(
        &input.caller.peer_id,
        input.share_id,
        input.thread_id,
        input.external_request_id,
    );
    let (queued_id, newly_enqueued) = {
        let mut store = core.state.store.lock();
        if let Err(reason) = evaluate_share_access(
            &store,
            &db,
            &config,
            ShareAccessRequest {
                caller: input.caller,
                share_id: input.share_id,
                target_thread_id: input.thread_id,
                mode: ExternalAccessMode::Write,
                min_share_set_version: input.min_share_set_version,
            },
        )? {
            return Ok(Err(reason));
        }
        let framed = frame_external_context(
            input.kind,
            &input.caller.peer_id,
            input.share_id,
            input.text,
        );
        if let Some(existing) = store.queued_or_delivered(input.thread_id, &request_uuid)? {
            if existing.prompt == framed {
                (existing.id, false)
            } else {
                bail!(
                    "Conflicting payload for external request `{}`",
                    input.external_request_id
                );
            }
        } else if store
            .external_team_caller_for_request(input.thread_id, &request_uuid)?
            .is_some()
        {
            bail!(
                "External request `{}` was already settled and cannot be reused",
                input.external_request_id
            );
        } else {
            let (msg, _) = store.enqueue_request(
                input.thread_id,
                framed,
                Vec::new(),
                Vec::new(),
                crate::delegation::Caller::external_team(
                    input.caller,
                    input.share_id,
                    input.external_request_id,
                ),
                Some(request_uuid),
            )?;
            (msg.id, true)
        }
    };
    if newly_enqueued {
        crate::queue::emit(core, input.thread_id)?;
        crate::queue::advance(
            core,
            input.thread_id,
            None,
            crate::queue::Delivery::Queue,
            epochs,
        );
    }
    Ok(Ok(queued_id))
}

pub(crate) fn blocking_move_state(root: &Path) -> Result<Vec<String>> {
    Ok(match TeamSharingDb::open_if_exists(root)? {
        Some(db) => db.blocking_move_entries()?,
        None => Vec::new(),
    })
}

pub(crate) fn clear_blocking_move_state(root: &Path) -> Result<Vec<String>> {
    Ok(match TeamSharingDb::open_if_exists(root)? {
        Some(mut db) => db.clear_move_entries()?,
        None => Vec::new(),
    })
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryPeer {
    pub peer_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub host_ids: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryShare {
    pub share_id: String,
    pub owner_id: String,
    pub target_kind: ShareTargetKind,
    pub target_id: String,
    pub host_ids: Vec<String>,
    pub permission: SharePermission,
    pub version: i64,
}

/// Pluggable directory provider for discovering teammates and shared targets.
pub trait TeamDirectory: Send + Sync + 'static {
    fn id(&self) -> &'static str;
    fn label(&self) -> &'static str {
        self.id()
    }
    fn is_available(&self, core: &Core) -> bool;
    fn list_peers<'a>(&'a self, core: &'a Core) -> BoxFuture<'a, Result<Vec<DirectoryPeer>>>;
    fn list_shares<'a>(&'a self, core: &'a Core) -> BoxFuture<'a, Result<Vec<DirectoryShare>>>;
}

pub fn directories() -> Vec<Arc<dyn TeamDirectory>> {
    crate::modules::team_directories()
}
