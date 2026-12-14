use std::{path::Path, sync::Arc, time::Duration};

use anyhow::{Context, Result};
use serde_json::json;
use uuid::Uuid;

use crate::{
    action::{Action, Actor},
    app::{Core, Events, Install, NoopPlatform, State},
    delegation::{Caller, PeerKind, RequestState, WatchScope},
    model::{FailedOn, Persistence, RuntimeEvent, Status, Workspace},
    queue::QueueState,
    stop_all_tests::{locked_store, reopen_with},
    store::Store,
};

const GATEWAY: &str = "http://gateway.test/v1";
const SINCE: &str = "2026-10-19T23:16:04Z";

fn create(store: &mut Store, title: &str) -> Result<String> {
    let id = Uuid::new_v4().to_string();
    store.create(
        &id,
        title,
        Workspace {
            cwd: "/tmp".into(),
            repository: None,
            branch: None,
            head: None,
            dirty: false,
            observed_at: String::new(),
            remote: None,
        },
    )?;
    Ok(id)
}

fn accept(store: &mut Store, id: &str, caller: Caller) -> Result<String> {
    let (message, _) =
        store.enqueue_request(id, "Do work".into(), Vec::new(), Vec::new(), caller, None)?;
    store.claim_queued(id, Some(&message.id))?;
    store.event(&json!({"kind":"modelItem","threadId":id,"item":{"type":"message","id":message.id,"role":"user","content":[{"type":"input_text","text":"Do work"}]}}))?;
    store.event(&json!({"kind":"status","threadId":id,"status":"running","turn":true}))?;
    Ok(message.id)
}

fn gateway_failure() -> FailedOn {
    FailedOn::Gateway {
        base_url: GATEWAY.into(),
        since: SINCE.into(),
        attempts: 16,
    }
}

/// Fails `id`'s turn the way the agent loop does, returning the watch
/// digests the status event owes.
fn fail(
    store: &mut Store,
    id: &str,
    failed_on: Option<FailedOn>,
) -> Result<Vec<(String, crate::delegation::PeerEvent)>> {
    let previous = store.thread(id)?.status;
    let event = RuntimeEvent::Status {
        status: Status::Failed,
        turn: false,
        failed_on,
    };
    let mut value = serde_json::to_value(&event)?;
    value["threadId"] = json!(id);
    store.event(&json!({"kind":"item","threadId":id,"item":{
        "id":Uuid::new_v4().to_string(),"threadId":id,"kind":"error","state":"complete",
        "text":"request to messages failed: error sending request (unreachable for 10m02s, 16 attempts)"
    }}))?;
    store.event(&value)?;
    if store.thread(id)?.persistent.is_none() {
        store.pause_queue(id)?;
    }
    store.watch_event(id, previous, &event)
}

fn pending_watches(store: &Store, recipient: &str) -> Result<Vec<serde_json::Value>> {
    crate::store::rows(
        &store.conn,
        "SELECT body FROM peer_inbox WHERE recipient=?1 AND consumed=0 AND json_extract(body,'$.kind')='watch' ORDER BY seq",
        [recipient],
    )
}

#[test]
fn gateway_failures_reach_a_watcher_as_one_coalesced_digest() -> Result<()> {
    let root = tempfile::tempdir()?;
    let mut store = Store::open(root.path())?;
    let watcher = create(&mut store, "Chief of Staff")?;
    let first = create(&mut store, "First worker")?;
    let second = create(&mut store, "Second worker")?;
    let other = create(&mut store, "Broken worker")?;
    for worker in [&first, &second, &other] {
        store.subscribe(&watcher, WatchScope::Thread, Some(worker))?;
        accept(&mut store, worker, Caller::User)?;
    }
    assert!(fail(&mut store, &first, Some(gateway_failure()))?.is_empty());
    assert!(fail(&mut store, &second, Some(gateway_failure()))?.is_empty());
    let unrelated = fail(&mut store, &other, None)?;
    assert_eq!(unrelated.len(), 1);
    assert!(
        unrelated[0].1.text.contains("failed"),
        "{}",
        unrelated[0].1.text
    );
    assert_eq!(pending_watches(&store, &watcher)?.len(), 1);

    let thread = store.thread(&first)?;
    assert_eq!(thread.status, Status::Failed);
    assert_eq!(thread.failed_on, Some(gateway_failure()));
    assert!(store.thread(&other)?.failed_on.is_none());
    let failed: Vec<String> = store
        .gateway_failed(GATEWAY)?
        .into_iter()
        .map(|thread| thread.id)
        .collect();
    assert_eq!(failed, [first.clone(), second.clone()]);
    assert_eq!(store.gateway_endpoints()?, [GATEWAY.to_owned()]);

    let threads = store.gateway_failed(GATEWAY)?;
    let digests = store.gateway_digest(&threads, |listing| format!("Outage: {listing}"))?;
    assert_eq!(digests.len(), 1);
    assert_eq!(digests[0].0, watcher);
    assert_eq!(digests[0].1.kind, PeerKind::Watch);
    assert_eq!(
        digests[0].1.text,
        format!("Outage: \"First worker\" ({first}), \"Second worker\" ({second})")
    );
    let pending = pending_watches(&store, &watcher)?;
    assert_eq!(pending.len(), 2);
    assert_eq!(pending[1]["id"], digests[0].1.id);
    assert!(store.gateway_digest(&[], |_| unreachable!())?.is_empty());
    Ok(())
}

#[test]
fn an_answering_gateway_resumes_only_the_threads_that_failed_on_it() -> Result<()> {
    let root = tempfile::tempdir()?;
    let mut store = Store::open(root.path())?;
    let caller = create(&mut store, "Chief of Staff")?;
    let first = create(&mut store, "First worker")?;
    let second = create(&mut store, "Second worker")?;
    let other = create(&mut store, "Broken worker")?;
    store.subscribe(&caller, WatchScope::All, None)?;
    accept(
        &mut store,
        &first,
        Caller::Thread {
            thread: caller.clone(),
        },
    )?;
    accept(&mut store, &second, Caller::User)?;
    accept(&mut store, &other, Caller::User)?;
    fail(&mut store, &first, Some(gateway_failure()))?;
    fail(&mut store, &second, Some(gateway_failure()))?;
    fail(&mut store, &other, None)?;

    let mut resumed = Vec::new();
    for thread in store.gateway_failed(GATEWAY)? {
        let (message, _) = store.enqueue_resume(&thread.id, Uuid::new_v4().to_string())?;
        assert!(
            message.prompt.starts_with("Model gateway was unreachable "),
            "{}",
            message.prompt
        );
        assert!(message.prompt.contains("; resuming."), "{}", message.prompt);
        assert_eq!(message.interrupted_at.as_deref(), Some(SINCE));
        resumed.push(thread);
    }
    let queued = store.queued(Some(&first))?;
    assert_eq!(queued.len(), 1);
    assert_eq!(queued[0].from.as_deref(), Some(caller.as_str()));
    assert_eq!(store.queued(Some(&second))?[0].from, None);
    assert!(store.queued(Some(&other))?.is_empty());
    assert_eq!(store.requests(&first, RequestState::Queued)?.len(), 1);
    assert!(
        store
            .enqueue_resume(&other, Uuid::new_v4().to_string())
            .is_err()
    );

    let digests = store.gateway_digest(&resumed, |listing| format!("Resumed: {listing}"))?;
    assert_eq!(digests.len(), 1);
    assert_eq!(digests[0].0, caller);
    assert!(digests[0].1.text.contains(&first) && digests[0].1.text.contains(&second));
    assert!(!digests[0].1.text.contains(&other));

    store.claim_queued(&first, None)?;
    store.event(&json!({"kind":"status","threadId":first,"status":"running","turn":true}))?;
    let thread = store.thread(&first)?;
    assert_eq!(thread.status, Status::Running);
    assert!(thread.failed_on.is_none());
    assert!(store.gateway_failed(GATEWAY)?.len() == 1);
    Ok(())
}

#[test]
fn a_persistent_thread_tick_and_the_gateway_resume_never_both_queue() -> Result<()> {
    let root = tempfile::tempdir()?;
    let mut store = Store::open(root.path())?;
    let id = create(&mut store, "Standing watch")?;
    store.set_persistent(&id, Some(Persistence::new(600)))?;
    accept(&mut store, &id, Caller::User)?;
    fail(&mut store, &id, Some(gateway_failure()))?;
    let thread = store.thread(&id)?;
    assert!(
        thread.armed_tick(),
        "the backoff re-arm stays as a fallback"
    );
    assert_eq!(thread.persistent.unwrap().failures, 1);

    assert!(store.gateway_resume_needed(&id)?);
    let (message, _) = store.enqueue_resume(&id, Uuid::new_v4().to_string())?;
    assert!(message.prompt.starts_with("Model gateway was unreachable "));
    assert!(!store.gateway_resume_needed(&id)?);
    let thread = store.thread(&id)?;
    assert!(thread.sleep.is_none(), "the resume disarms the tick");
    assert!(
        store
            .wake_requests_due("2099-06-15T16:00:00.000Z")?
            .is_empty()
    );
    assert_eq!(store.queued(Some(&id))?.len(), 1);

    let late = create(&mut store, "Late watch")?;
    store.set_persistent(&late, Some(Persistence::new(600)))?;
    accept(&mut store, &late, Caller::User)?;
    fail(&mut store, &late, Some(gateway_failure()))?;
    let woke = store.wake_requests_due("2099-06-15T16:00:00.000Z")?;
    assert_eq!(woke.len(), 1);
    assert!(woke[0].1.prompt.starts_with("Tick:"));
    assert_eq!(store.queued(Some(&late))?.len(), 1);
    assert_eq!(store.thread(&late)?.status, Status::Failed);
    assert!(!store.gateway_resume_needed(&late)?);
    assert_eq!(
        store
            .gateway_failed(GATEWAY)?
            .into_iter()
            .map(|thread| thread.id)
            .collect::<Vec<_>>(),
        [id.clone(), late.clone()]
    );
    Ok(())
}

/// Retry pressed twice, or beside the probe's own recovery, while a drain
/// holds the first one: one outage, one resume, whatever interrupted the
/// thread before it.
#[test]
fn one_outage_queues_one_resume_however_often_it_is_asked_for() -> Result<()> {
    let root = tempfile::tempdir()?;
    let mut store = Store::open(root.path())?;
    let id = create(&mut store, "Retried twice")?;
    accept(&mut store, &id, Caller::User)?;
    store.event(&json!({"kind":"status","threadId":id,"status":"disconnected"}))?;
    store.event(&json!({"kind":"status","threadId":id,"status":"running","turn":true}))?;
    fail(&mut store, &id, Some(gateway_failure()))?;

    let resume = |store: &mut Store| store.enqueue_resume(&id, Uuid::new_v4().to_string());
    let (first, _) = resume(&mut store)?;
    assert_eq!(first.interrupted_at.as_deref(), Some(SINCE));
    assert_eq!(resume(&mut store)?.0.id, first.id);
    assert_eq!(store.queued(Some(&id))?.len(), 1);

    // Being sent, it is still that resume.
    store.claim_queued(&id, Some(&first.id))?;
    assert_eq!(resume(&mut store)?.0.id, first.id);
    assert_eq!(store.queued(Some(&id))?.len(), 1);
    Ok(())
}

#[tokio::test]
async fn stop_after_restart_cancels_gateway_recovery_durably() -> Result<()> {
    for queued in [false, true] {
        let root = tempfile::tempdir()?;
        let (core, id) = restarted_failure(root.path(), queued)?;
        crate::action::dispatch(&core, Actor::User, Action::Stop { id: id.clone() }).await?;
        assert_stopped(&core.state.store.lock(), &id, usize::from(queued))?;
        crate::gateway::resume(&core, GATEWAY).await;
        drain_tasks(&core).await?;
        assert_stopped(&core.state.store.lock(), &id, usize::from(queued))?;

        let store = reopen_with(core, || Store::open(root.path())).await?;
        assert_stopped(&store, &id, usize::from(queued))?;
        assert!(store.gateway_endpoints()?.is_empty());
    }
    Ok(())
}

#[tokio::test]
async fn gateway_recovery_rechecks_stop_after_selecting_a_failed_thread() -> Result<()> {
    for queued in [false, true] {
        let root = tempfile::tempdir()?;
        let (core, id) = restarted_failure(root.path(), queued)?;
        let guard = core.state.agent.lock_delivery(&id).await?;
        let stop = crate::action::dispatch(&core, Actor::User, Action::Stop { id: id.clone() });
        tokio::pin!(stop);
        assert!(futures_util::poll!(&mut stop).is_pending());
        let recovery = crate::gateway::resume(&core, GATEWAY);
        tokio::pin!(recovery);
        assert!(futures_util::poll!(&mut recovery).is_pending());
        drop(guard);
        stop.await?;
        recovery.await;
        drain_tasks(&core).await?;
        assert_stopped(&core.state.store.lock(), &id, usize::from(queued))?;
    }
    Ok(())
}

/// A thread the user stopped with Stop All while its gateway was down stays
/// stopped when the gateway answers: recovery resumes only what the outage
/// paused, and leaves a Stop All for Resume All.
#[tokio::test]
async fn gateway_recovery_leaves_a_thread_stop_all_stopped() -> Result<()> {
    let root = tempfile::tempdir()?;
    let (core, id) = restarted_failure(root.path(), false)?;
    let drain = crate::agent::drain(&core);
    // Sent during a drain, the message waits, held, and lifts the outage's
    // pause, so Stop All takes the thread.
    let (_, held) = crate::queue::submit(
        &core,
        &id,
        "Do work".into(),
        Vec::new(),
        Vec::new(),
        crate::queue::Delivery::Now,
        crate::queue::RequestOrigin::Send {
            request: None,
            from: None,
        },
        core.state.agent.epochs(&id),
    )?;
    let result = crate::action::dispatch(
        &core,
        Actor::User,
        Action::StopAll {
            include_acting: false,
        },
    )
    .await?;
    assert_eq!(result["paused"], 1, "{result}");
    crate::gateway::resume(&core, GATEWAY).await;
    drop(drain);
    held.await??;
    drain_tasks(&core).await?;
    let store = core.state.store.lock();
    let thread = store.thread(&id)?;
    assert!(thread.queue_paused, "Stop All's pause stands");
    assert!(thread.stopped_by_all, "Stop All's mark stands");
    assert_eq!(
        store.queued(Some(&id))?.len(),
        1,
        "the message waits for Resume All"
    );
    Ok(())
}

#[tokio::test]
async fn stop_blocks_gateway_delivery_already_queued_for_dispatch() -> Result<()> {
    for queued in [false, true] {
        let root = tempfile::tempdir()?;
        let (core, id) = restarted_failure(root.path(), queued)?;
        crate::gateway::resume(&core, GATEWAY).await;
        assert!(!core.state.store.lock().thread(&id)?.queue_paused);
        assert_eq!(core.state.store.lock().queued(Some(&id))?.len(), 1);

        crate::action::dispatch(&core, Actor::User, Action::Stop { id: id.clone() }).await?;
        drain_tasks(&core).await?;
        assert_stopped(&core.state.store.lock(), &id, 1)?;
    }
    Ok(())
}

#[tokio::test]
async fn gateway_recovery_after_restart_makes_one_request_deliverable() -> Result<()> {
    for queued in [false, true] {
        let root = tempfile::tempdir()?;
        let (core, id) = restarted_failure(root.path(), queued)?;
        let before = core.state.store.lock().queued(Some(&id))?;
        assert!(core.state.store.lock().thread(&id)?.queue_paused);
        crate::gateway::resume(&core, GATEWAY).await;
        {
            let mut store = core.state.store.lock();
            assert!(!store.thread(&id)?.queue_paused);
            let messages = store.queued(Some(&id))?;
            assert_eq!(messages.len(), 1);
            if queued {
                assert_eq!(messages[0].id, before[0].id);
            } else {
                assert_eq!(messages[0].interrupted_at.as_deref(), Some(SINCE));
            }
            let claimed = store
                .claim_queued(&id, None)?
                .context("Recovery was not deliverable")?;
            assert_eq!(claimed.id, messages[0].id);
            assert_eq!(claimed.state, QueueState::Sending);
        }
        drain_tasks(&core).await?;
    }
    Ok(())
}

/// What River Pilot told `id` as it resumed it.
fn resume_notes(store: &Store, id: &str) -> Result<Vec<String>> {
    Ok(crate::store::rows(
        &store.conn,
        "SELECT body FROM peer_inbox WHERE recipient=?1 AND json_extract(body,'$.from')=?2 ORDER BY seq",
        rusqlite::params![id, crate::errors::SENDER],
    )?
    .into_iter()
    .filter_map(|event| event["text"].as_str().map(str::to_owned))
    .collect())
}

/// Starts `id`'s turn the way a worker's report wakes its captain.
fn wake_by_peer(store: &mut Store, id: &str, from: &str) -> Result<()> {
    store.post_peer(id, from, None, PeerKind::Message, "The first part is done")?;
    crate::agent::mark_peer_wake(store, id)?;
    assert!(store.thread(id)?.peer_only);
    Ok(())
}

/// A captain the outage cut off while it read a worker's report answers no
/// request, so there is none to queue again: it is resumed with a note, once,
/// by the probe or by Retry.
#[tokio::test]
async fn an_outage_in_a_turn_a_peer_began_is_resumed_once() -> Result<()> {
    for retried in [false, true] {
        let root = tempfile::tempdir()?;
        let captain = {
            let mut store = Store::open(root.path())?;
            let captain = create(&mut store, "Captain")?;
            let worker = create(&mut store, "Worker")?;
            wake_by_peer(&mut store, &captain, &worker)?;
            fail(&mut store, &captain, Some(gateway_failure()))?;
            captain
        };
        let core = core_at(root.path())?;
        // Holds the turn, so what would start it stays to be read.
        let drain = crate::agent::drain(&core);
        let retry = || {
            crate::action::dispatch(
                &core,
                Actor::User,
                Action::Resume {
                    id: captain.clone(),
                    request: Uuid::new_v4().to_string(),
                },
            )
        };
        if retried {
            retry().await?;
            crate::gateway::resume(&core, GATEWAY).await;
        } else {
            crate::gateway::resume(&core, GATEWAY).await;
            crate::gateway::resume(&core, GATEWAY).await;
        }
        {
            let store = core.state.store.lock();
            let thread = store.thread(&captain)?;
            assert_eq!(thread.status, Status::Idle);
            assert!(thread.failed_on.is_none());
            assert!(!thread.queue_paused);
            let notes = resume_notes(&store, &captain)?;
            assert_eq!(notes.len(), 1, "{notes:?}");
            assert!(
                notes[0].starts_with("Model gateway was unreachable"),
                "{notes:?}"
            );
            assert!(crate::agent::decide_peer_wake(&store, &captain)?.is_some());
        }
        drop(drain);
        core.state.agent.request_stop(&captain);
    }
    Ok(())
}

/// Stop after the outage holds a captain's turn too.
#[tokio::test]
async fn stop_holds_an_outage_in_a_turn_a_peer_began() -> Result<()> {
    let root = tempfile::tempdir()?;
    let captain = {
        let mut store = Store::open(root.path())?;
        let captain = create(&mut store, "Captain")?;
        let worker = create(&mut store, "Worker")?;
        wake_by_peer(&mut store, &captain, &worker)?;
        fail(&mut store, &captain, Some(gateway_failure()))?;
        captain
    };
    let core = core_at(root.path())?;
    let before = core.state.agent.epochs(&captain);
    core.state.agent.request_stop(&captain);
    assert!(crate::action::release_peer_only(&core, &captain, before)?.is_none());
    crate::action::dispatch(
        &core,
        Actor::User,
        Action::Stop {
            id: captain.clone(),
        },
    )
    .await?;
    crate::gateway::resume(&core, GATEWAY).await;
    let store = core.state.store.lock();
    assert!(resume_notes(&store, &captain)?.is_empty());
    assert!(store.thread(&captain)?.queue_paused);
    Ok(())
}

/// Retry on a captain brings back the workers that failed with it, each once
/// its own server answers, not a probe interval later.
#[tokio::test]
async fn retry_on_a_captain_resumes_the_workers_that_failed_with_it() -> Result<()> {
    let root = tempfile::tempdir()?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let answering = format!("http://{}/v1", listener.local_addr()?);
    let server = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let mut request = [0; 4096];
            if stream.read(&mut request).await.is_ok() {
                stream
                    .write_all(
                        b"HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}",
                    )
                    .await
                    .ok();
            }
        }
    });
    let failed = |base_url: &str| {
        Some(FailedOn::Gateway {
            base_url: base_url.into(),
            since: SINCE.into(),
            attempts: 16,
        })
    };
    let (captain, worker, unreachable) = {
        let mut store = Store::open(root.path())?;
        let captain = create(&mut store, "Captain")?;
        let worker = create(&mut store, "Worker")?;
        let unreachable = create(&mut store, "Worker on a server still down")?;
        accept(&mut store, &captain, Caller::User)?;
        for (id, base_url) in [
            (&worker, answering.as_str()),
            (&unreachable, "http://127.0.0.1:1/v1"),
        ] {
            let caller = Caller::Thread {
                thread: captain.clone(),
            };
            accept(&mut store, id, caller)?;
            fail(&mut store, id, failed(base_url))?;
        }
        fail(&mut store, &captain, Some(gateway_failure()))?;
        (captain, worker, unreachable)
    };
    let core = core_at(root.path())?;
    let drain = crate::agent::drain(&core);
    crate::gateway::start(&core);
    assert_eq!(
        core.state.store.lock().thread(&worker)?.status,
        Status::Failed
    );
    crate::action::dispatch(
        &core,
        Actor::User,
        Action::Resume {
            id: captain.clone(),
            request: Uuid::new_v4().to_string(),
        },
    )
    .await?;
    // Well inside the minute a probe first waits.
    tokio::time::timeout(Duration::from_secs(20), async {
        while core.state.store.lock().queued(Some(&worker))?.is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        anyhow::Ok(())
    })
    .await
    .context("The worker was not resumed with its captain")??;
    {
        let store = core.state.store.lock();
        let queued = store.queued(Some(&worker))?;
        assert_eq!(queued.len(), 1);
        let requests = store.requests(&worker, RequestState::Queued)?;
        assert_eq!(requests.len(), 1);
        assert_eq!(
            requests[0].caller,
            Caller::Thread {
                thread: captain.clone()
            },
            "the worker still answers its captain"
        );
        assert_eq!(store.queued(Some(&captain))?.len(), 1);
        assert!(store.queued(Some(&unreachable))?.is_empty());
        assert_eq!(store.thread(&unreachable)?.status, Status::Failed);
    }
    server.abort();
    for id in [&captain, &worker, &unreachable] {
        core.state.agent.request_stop(id);
    }
    drop(drain);
    Ok(())
}

/// A captain told that its worker failed hears that River Pilot brings the
/// worker back, so it does not redo or reassign the work; a failure of any
/// other kind stays the captain's to handle.
#[test]
fn a_workers_outage_tells_its_captain_that_it_resumes() -> Result<()> {
    let root = tempfile::tempdir()?;
    let mut store = Store::open(root.path())?;
    let captain = create(&mut store, "Captain")?;
    let cut_off = create(&mut store, "Cut off")?;
    let broken = create(&mut store, "Broken")?;
    for (worker, failed_on) in [(&cut_off, Some(gateway_failure())), (&broken, None)] {
        let resumes = failed_on.is_some();
        let caller = Caller::Thread {
            thread: captain.clone(),
        };
        accept(&mut store, worker, caller)?;
        fail(&mut store, worker, failed_on)?;
        let failures = crate::store::rows(
            &store.conn,
            "SELECT body FROM peer_inbox WHERE recipient=?1 AND json_extract(body,'$.from')=?2",
            [&captain, worker],
        )?;
        assert_eq!(failures.len(), 1);
        assert_eq!(failures[0]["kind"], "failure");
        let text = failures[0]["text"].as_str().context("No text")?;
        assert!(text.contains("error sending request"), "{text}");
        assert_eq!(text.contains(crate::delegation::OUTAGE_NOTE), resumes);
    }
    Ok(())
}

/// A request that gets through after an outage says the network is back, so
/// the threads that gave up on it are asked for at once.
#[tokio::test]
async fn a_call_that_gets_through_after_an_outage_asks_for_the_rest() -> Result<()> {
    use river_pilot_harness::{Event, responses::Retry};
    for cut_off in [false, true] {
        let (_root, core) = crate::session_tests::core()?;
        let id = create(&mut core.state.store.lock(), "Cut off")?;
        let asked = core.state.gateway_ask.subscribe();
        let (session, events) = tokio::sync::mpsc::channel(8);
        let forwarder = tokio::spawn(crate::agent::forward(
            core.clone(),
            id.clone(),
            1,
            core.state.agent.kill_epoch(&id),
            1_000,
            900,
            events,
        ));
        session
            .send(Event::Status(river_pilot_harness::Status::Running))
            .await?;
        if cut_off {
            let retry = Retry {
                attempt: 1,
                max_attempts: 0,
                delay: Duration::from_secs(1),
                reason: "connection refused".into(),
                unreachable_since: Some(std::time::SystemTime::now()),
                rate_limited_since: None,
                provider: None,
                busy_scope: None,
            };
            session
                .send(Event::Retry {
                    retry: Some(retry),
                    discard: false,
                })
                .await?;
        }
        let answered = Event::Answered(crate::agent_tests::gateway_routing());
        session.send(answered).await?;
        session
            .send(Event::Status(river_pilot_harness::Status::Idle))
            .await?;
        drop(session);
        forwarder.await?;
        assert_eq!(asked.has_changed()?, cut_off);
    }
    Ok(())
}

fn restarted_failure(root: &Path, queued: bool) -> Result<(Core, String)> {
    let mut store = Store::open(root)?;
    let id = create(&mut store, "Restarted worker")?;
    accept(&mut store, &id, Caller::User)?;
    if queued {
        store.enqueue(&id, "Next request".into(), Vec::new(), Vec::new())?;
    }
    fail(&mut store, &id, Some(gateway_failure()))?;
    drop(store);
    let core = core_at(root)?;
    assert_eq!(core.state.store.lock().thread(&id)?.status, Status::Failed);
    Ok((core, id))
}

/// River Pilot started on the store at `root`.
fn core_at(root: &Path) -> Result<Core> {
    struct Silent;
    impl Events for Silent {
        fn emit(&self, _: &str, _: serde_json::Value) -> Result<()> {
            Ok(())
        }
    }

    let config = crate::config::Config {
        providers: vec![crate::provider::Provider::new(
            "test",
            crate::provider::Api::Responses,
            "http://127.0.0.1:1/v1",
            river_pilot_harness::Credential::Token("test-key".into()),
        )],
        ..crate::config::Config::default()
    };
    let state = State::new(
        Install {
            root: root.to_path_buf(),
            resource_dir: root.to_path_buf(),
            system_config_dir: root.to_path_buf(),
            version: "test".into(),
        },
        locked_store(root)?,
        config,
        None,
    )?;
    Ok(Core::new(
        Arc::new(state),
        Arc::new(Silent),
        Arc::new(NoopPlatform),
    ))
}

async fn drain_tasks(core: &Core) -> Result<()> {
    tokio::time::timeout(Duration::from_secs(2), async {
        while core.runtime().metrics().num_alive_tasks() > 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .context("Waiting for gateway delivery tasks to finish")
}

fn assert_stopped(store: &Store, id: &str, queued: usize) -> Result<()> {
    let thread = store.thread(id)?;
    assert_eq!(thread.status, Status::Idle);
    assert!(thread.failed_on.is_none());
    assert!(thread.queue_paused);
    assert!(store.gateway_failed(GATEWAY)?.is_empty());
    let messages = store.queued(Some(id))?;
    assert_eq!(messages.len(), queued);
    assert!(
        messages
            .iter()
            .all(|message| message.state == QueueState::Queued)
    );
    Ok(())
}

#[test]
fn resume_prompt_names_the_outage_in_local_time() -> Result<()> {
    let prompt = crate::gateway::resume_prompt("2026-10-19T23:16:04Z", "2026-10-19T23:43:30Z")?;
    assert!(
        prompt.starts_with("Model gateway was unreachable "),
        "{prompt}"
    );
    assert!(prompt.contains("; resuming."), "{prompt}");
    assert!(crate::gateway::resume_prompt("yesterday", "2026-10-19T23:43:30Z").is_err());
    Ok(())
}
