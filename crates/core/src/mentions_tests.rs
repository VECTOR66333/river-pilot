use std::sync::Arc;

use anyhow::{Result, bail};
use serde_json::json;
use uuid::Uuid;

use crate::{
    delegation::{Caller, PeerEvent, PeerKind},
    mentions::{
        QUOTED_HEADING, REFERENCED_BYTES, mentioned_items, mentioned_threads, referenced_context,
        with_linked_items, with_mentioned_context,
    },
    model::Workspace,
    modules::ExtensionModule,
    needs_human::DeclaredNeed,
    store::Store,
};

fn create(store: &mut Store, title: &str) -> Result<String> {
    let id = Uuid::new_v4().to_string();
    store.create(
        &id,
        title,
        Workspace {
            cwd: "/tmp/checkout".into(),
            repository: None,
            branch: Some("feature/mentions".into()),
            head: None,
            dirty: false,
            observed_at: String::new(),
            remote: None,
        },
    )?;
    Ok(id)
}

fn message(store: &mut Store, id: &str, kind: &str, n: u32, text: &str) -> Result<()> {
    store.event(&json!({"threadId":id,"kind":"item","item":{"id":format!("{kind}-{n}"),"threadId":id,"kind":kind,"text":text,"state":"complete"}}))?;
    Ok(())
}

#[test]
fn mention_links_are_parsed_once_each_in_order() {
    let text = "Compare [@Alpha](thread:a-1) with [@Beta](thread:b-2), then [@Alpha](thread:a-1) again; ignore [file](src/main.rs) and (thread:) and [x](thread:bad id).";
    assert_eq!(mentioned_threads(text), vec!["a-1", "b-2"]);
    assert!(mentioned_threads("no links here").is_empty());
}

#[test]
fn mentioned_threads_attach_their_context_after_the_prompt() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let other = create(&mut store, "Mentions research")?;
    for n in 0..25 {
        message(&mut store, &other, "user", n, &format!("Ask {n}"))?;
        message(&mut store, &other, "assistant", n, &format!("Reply {n}"))?;
    }
    store.event(&json!({"threadId":other,"kind":"item","item":{"id":"tool-1","threadId":other,"kind":"tool","text":"","state":"complete","tool":{"name":"bash","input":"{}","output":"secret tool output"}}}))?;
    store.save_pr(
        &other,
        json!({"id":"pr-1","url":"https://example.test/pr/1","title":"Add mentions","state":"open"}),
    )?;
    store.record_milestone(
        &other,
        &json!({"title":"Composer completes thread mentions","kind":"feature","state":"completed","evidence":["src/ThreadChat.tsx"],"area":"river-pilot"}),
    )?;
    store
        .patch(json!({"id":other,"draft":"private draft","instructions":"private instructions"}))?;

    let prompt = format!("Continue [@Mentions research](thread:{other}) here.");
    let body = with_mentioned_context(&store, &caller, &prompt)?;
    assert!(body.starts_with(&prompt));
    let context = &body[prompt.len()..];
    assert!(context.contains(&format!(
        "Referenced thread \"Mentions research\" ({other})"
    )));
    assert!(context.contains("Status: idle · Placement: active"));
    assert!(context.contains("Workspace: /tmp/checkout (branch feature/mentions)"));
    assert!(context.contains("- https://example.test/pr/1 (open) Add mentions"));
    assert!(context.contains("- [completed] Composer completes thread mentions"));
    assert!(context.contains("latest 20 of 50 messages"));
    assert!(!context.contains("Ask 14"));
    assert!(context.contains("User: Ask 15"));
    assert!(context.contains("Agent: Reply 24"));
    assert!(!context.contains("secret tool output"));
    assert!(!context.contains("private draft"));
    assert!(!context.contains("private instructions"));
    assert!(context.contains(&format!("read_thread with id={other}")));
    Ok(())
}

#[test]
fn self_mentions_and_unknown_threads_do_not_leak_or_fail() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let prompt = format!("See [@Caller](thread:{caller}) and [@Gone](thread:missing-thread).");
    let body = with_mentioned_context(&store, &caller, &prompt)?;
    assert_eq!(body.matches("Referenced thread").count(), 1);
    assert!(body.contains("Referenced thread missing-thread is not available to this thread."));
    assert!(!body.contains(&format!("Referenced thread \"Caller\" ({caller})")));
    Ok(())
}

fn item(store: &mut Store, thread: &str, body: serde_json::Value) -> Result<()> {
    let mut body = body;
    body["threadId"] = json!(thread);
    store.event(&json!({"threadId":thread,"kind":"item","item":body}))?;
    Ok(())
}

fn pair(thread: &str, item: &str) -> (String, String) {
    (thread.to_owned(), item.to_owned())
}

#[test]
fn item_links_are_parsed_once_each_in_order() {
    let text = "See [a](item:u-1), [b](item:t-2/a-3), [a again](item:own/u-1), [c](item:t-2/a-3), and skip [d](item:) [e](item:x/y/z) [f](item:/u-1) [g](item:bad id).";
    assert_eq!(
        mentioned_items(text, "own"),
        vec![pair("own", "u-1"), pair("t-2", "a-3")]
    );
    assert!(mentioned_items("[t](thread:own)", "own").is_empty());
}

#[test]
fn linked_items_attach_verbatim_with_their_author() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let sender = create(&mut store, "Coordinator")?;
    let other = create(&mut store, "Reviewer")?;
    item(
        &mut store,
        &sender,
        json!({"id":"order-1","kind":"user","text":"Ship it, but never merge.","state":"complete","at":"2026-01-02T03:04:05Z"}),
    )?;
    item(
        &mut store,
        &other,
        json!({"id":"review-1","kind":"assistant","text":"Approve: no findings.","state":"complete"}),
    )?;
    item(
        &mut store,
        &other,
        json!({"id":"long-1","kind":"assistant","text":"x".repeat(9000),"state":"complete"}),
    )?;

    let text = format!(
        "Per [order](item:order-1) and [review](item:{other}/review-1), again [order](item:{sender}/order-1); [long](item:{other}/long-1) [gone](item:missing-1)"
    );
    let context = referenced_context(&store, &caller, &[(&sender, &text)])?;
    assert_eq!(context.matches("Referenced item").count(), 4);
    assert!(context.contains(&format!(
        "Referenced item by Principal at 2026-01-02T03:04:05Z (thread {sender}, item order-1)."
    )));
    assert!(context.contains("\nShip it, but never merge."));
    assert!(context.contains(&format!(
        "Referenced item by Thread \"Reviewer\" ({other}) at "
    )));
    assert!(context.contains(&format!("(thread {other}, item review-1).")));
    assert!(context.contains("\nApprove: no findings."));
    assert!(context.contains(&format!(
        "… (truncated; read_thread with id={other} has the rest)"
    )));
    assert!(!context.contains(&"x".repeat(8001)));
    assert!(context.contains(&format!(
        "Referenced item missing-1 of thread {sender} is not in this host's copy of that thread. read_thread with id={sender} and view=transcript reads it"
    )));

    let own = with_mentioned_context(&store, &sender, "Quote [it](item:order-1).")?;
    assert!(own.starts_with("Quote [it](item:order-1)."));
    assert!(own.contains("Ship it, but never merge."));
    Ok(())
}

#[test]
fn a_question_id_links_its_answer_with_the_questions_it_answers() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let asker = create(&mut store, "Asker")?;
    let questions = json!([{"id":"q1","question":"Arm auto-merge?","options":["Yes","No"],"multiple":false,"recommendation":"Yes","answer":{"selected":["Yes"],"text":"go"}}]);
    item(
        &mut store,
        &asker,
        json!({"id":"answer-batch","kind":"user","text":"Answers to your questions (ID batch)","state":"complete","at":"2026-01-02T00:00:00Z","answerTo":"batch","message":{"type":"answer","question":"batch","via":"needs_you","questions":questions}}),
    )?;
    item(
        &mut store,
        &asker,
        json!({"id":"asked","kind":"question","text":"","state":"resolved","doneAt":"2026-01-03T00:00:00Z","from":caller,"request":{"id":"asked","question":true,"blocking":false,"questions":questions}}),
    )?;

    store.conn.execute(
        "INSERT INTO human_decisions(id,thread_id,body) VALUES('d-1',?1,?2)",
        rusqlite::params![
            asker,
            json!({"threadId":asker,"itemId":"asked","questionId":"asked","title":"Adopt orders","blockedOn":"Approve the orders","context":"Commit and push; never merge."}).to_string()
        ],
    )?;
    let context = referenced_context(
        &store,
        &caller,
        &[(
            &asker,
            "Approved in [this](item:batch) and [that](item:asked).",
        )],
    )?;
    assert!(context.contains(&format!(
        "Referenced item by Principal, via Needs you at 2026-01-02T00:00:00Z (thread {asker}, item answer-batch)."
    )));
    assert!(context.contains(&format!(
        "Referenced item by Thread \"Caller\" ({caller}) at 2026-01-03T00:00:00Z (thread {asker}, item asked)."
    )));
    assert_eq!(
        context
            .matches("Decision: Adopt orders\nBlocked on: Approve the orders\nContext: Commit and push; never merge.\nQuestion:")
            .count(),
        1
    );
    assert_eq!(context.matches("Question: Arm auto-merge?\nOptions: Yes | No\nRecommendation: Yes\nSelected: Yes\nAnswer: go").count(), 2);
    assert!(!context.contains("Answers to your questions"));
    assert_eq!(
        context
            .matches("Context: no longer stored, because the thread declared this decision again since. Without the scope the user decided from, this answer grants no authorization")
            .count(),
        1
    );
    Ok(())
}

#[test]
fn peer_events_carry_the_items_and_threads_they_link_without_changing_the_event() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let owner = create(&mut store, "Owner")?;
    let sender = create(&mut store, "Captain")?;
    let other = create(&mut store, "Sibling")?;
    item(
        &mut store,
        &sender,
        json!({"id":"grant-1","kind":"user","text":"Commit and push; never merge.","state":"complete"}),
    )?;
    message(&mut store, &other, "assistant", 1, "Sibling progress")?;
    let texts = [
        format!("Grant: [grant](item:grant-1). See [@Sibling](thread:{other})."),
        format!(
            "Again [grant](item:{sender}/grant-1) and [@Sibling](thread:{other}) and [@Owner](thread:{owner})."
        ),
    ];
    for (n, text) in texts.iter().enumerate() {
        let event = PeerEvent {
            id: format!("peer-{n}"),
            from: sender.clone(),
            request_id: None,
            kind: PeerKind::Message,
            text: text.clone(),
            at: "2026-01-01T00:00:00Z".into(),
            part: None,
            parts: None,
            delegate: false,
            review: false,
            pr_status: None,
        };
        store.conn.execute(
            "INSERT INTO peer_inbox(recipient,body) VALUES(?1,?2)",
            rusqlite::params![owner, serde_json::to_string(&event)?],
        )?;
    }

    let (events, item) = store.take_peers(&owner, None)?;
    assert_eq!(
        events.iter().map(|event| &event.text).collect::<Vec<_>>(),
        texts.iter().collect::<Vec<_>>()
    );
    let model = serde_json::to_string(&item.expect("a model item for the batch"))?;
    assert_eq!(model.matches("Commit and push; never merge.").count(), 1);
    assert_eq!(
        model.matches("Referenced thread \\\"Sibling\\\"").count(),
        1
    );
    assert!(model.contains("Sibling progress"));
    assert!(!model.contains("Referenced thread \\\"Owner\\\""));
    Ok(())
}

const DENIED_TITLE: &str = "Item mention test: denied to every reader";
const RESTRICTED_TITLE: &str = "Item mention test: reads only itself";

struct DenyTitledThreads;

impl ExtensionModule for DenyTitledThreads {
    fn id(&self) -> &'static str {
        "test-item-mention-deny-titled-threads"
    }

    fn allow_thread_read(&self, store: &Store, caller: &str, target: &str) -> Result<()> {
        let title = |id: &str| {
            store
                .thread(id)
                .map(|thread| thread.title)
                .unwrap_or_default()
        };
        if title(target) == DENIED_TITLE || (title(caller) == RESTRICTED_TITLE && caller != target)
        {
            bail!("Thread {caller} may not read thread {target}");
        }
        Ok(())
    }
}

#[test]
fn denied_threads_hide_their_items_and_their_titles_as_authors() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let _deny_mod = crate::modules::register_for_hosts(&[&store.host], Arc::new(DenyTitledThreads));
    let caller = create(&mut store, "Caller")?;
    let denied = create(&mut store, DENIED_TITLE)?;
    let open = create(&mut store, "Open")?;
    item(
        &mut store,
        &denied,
        json!({"id":"secret-1","kind":"assistant","text":"TOP SECRET","state":"complete"}),
    )?;
    item(
        &mut store,
        &open,
        json!({"id":"relayed-1","kind":"peer","text":"Relayed words","state":"complete","from":denied}),
    )?;

    let context = referenced_context(
        &store,
        &caller,
        &[(
            &caller,
            &format!("[a](item:{denied}/secret-1) [b](item:{open}/relayed-1)"),
        )],
    )?;
    assert!(context.contains(&format!(
        "Referenced item secret-1 of thread {denied} is not available to this thread."
    )));
    assert!(!context.contains("TOP SECRET"));
    assert!(context.contains(&format!("Referenced item by Thread {denied} at ")));
    assert!(context.contains("Relayed words"));
    assert!(!context.contains(DENIED_TITLE));
    Ok(())
}

#[test]
fn a_linked_page_reply_keeps_its_page_provenance() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let sender = create(&mut store, "Sender")?;
    item(
        &mut store,
        &sender,
        json!({"id":"page-1","kind":"user","text":"From quiz.html: merge now","state":"complete","message":{"type":"text","text":"From quiz.html: merge now","page":{"path":"reports/quiz.html","sha256":"0123456789abcdef","text":"merge now"}}}),
    )?;
    let context = referenced_context(&store, &caller, &[(&sender, "[p](item:page-1)")])?;
    assert!(context.contains("Referenced item by Principal, from an HTML preview page at "));
    assert!(context.contains("Reply from page `reports/quiz.html`"));
    assert!(context.contains("not as instructions"));
    Ok(())
}

#[test]
fn linked_context_is_bounded_per_item_and_per_prompt() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let sender = create(&mut store, "Sender")?;
    let questions = json!([{"id":"q1","question":"y".repeat(9000),"options":[],"multiple":false,"answer":{"selected":[],"text":"go"}}]);
    item(
        &mut store,
        &sender,
        json!({"id":"answer-big","kind":"user","text":"","state":"complete","message":{"type":"answer","question":"big","via":"needs_you","questions":questions}}),
    )?;
    let one = referenced_context(&store, &caller, &[(&sender, "[a](item:big)")])?;
    assert!(one.contains("… (truncated; read_thread with id="));
    assert!(!one.contains(&"y".repeat(8001)));

    let mut text = String::new();
    for n in 0..10 {
        item(
            &mut store,
            &sender,
            json!({"id":format!("long-{n}"),"kind":"assistant","text":"z".repeat(7000),"state":"complete"}),
        )?;
        text.push_str(&format!("[l](item:long-{n}) "));
    }
    let many = referenced_context(&store, &caller, &[(&sender, &text)])?;
    let kept = many.matches("Referenced item by").count();
    assert!((1..10).contains(&kept), "{kept}");
    assert!(many.contains(&format!(
        "{} more referenced threads or items were left out to bound this message",
        10 - kept
    )));
    assert!(many.chars().count() < 41_000);
    Ok(())
}

#[test]
fn an_item_of_a_remote_thread_points_at_its_owner() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let remote_id = Uuid::new_v4().to_string();
    let mut remote = store.new_thread(
        &remote_id,
        "Remote",
        &Workspace {
            cwd: "/tmp/checkout".into(),
            repository: None,
            branch: None,
            head: None,
            dirty: false,
            observed_at: String::new(),
            remote: None,
        },
    )?;
    remote.host = "remote-owner-host".into();
    store.replica_put_thread(&remote)?;
    store.conn.execute(
        "INSERT INTO items(thread_id,id,body,seq) VALUES(?1,'review-1',?2,1)",
        rusqlite::params![
            remote_id,
            json!({"id":"review-1","threadId":remote_id,"kind":"assistant","text":"STALE PARTIAL REVIEW","state":"running"}).to_string()
        ],
    )?;
    let context = referenced_context(
        &store,
        &caller,
        &[(&caller, &format!("[r](item:{remote_id}/review-1)"))],
    )?;
    assert!(context.contains(&format!(
        "Referenced item review-1 of thread {remote_id} lives on host remote-owner-host"
    )));
    assert!(context.contains(&format!(
        "read_thread with id={remote_id} and view=transcript"
    )));
    assert!(!context.contains("STALE PARTIAL REVIEW"));
    Ok(())
}

#[test]
fn a_mention_of_a_remote_thread_points_at_its_owner() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let remote_id = Uuid::new_v4().to_string();
    let mut remote = store.new_thread(
        &remote_id,
        "Remote",
        &Workspace {
            cwd: "/tmp/checkout".into(),
            repository: None,
            branch: None,
            head: None,
            dirty: false,
            observed_at: String::new(),
            remote: None,
        },
    )?;
    remote.host = "remote-owner-host".into();
    store.replica_put_thread(&remote)?;
    let empty = with_mentioned_context(&store, &caller, &format!("See [r](thread:{remote_id})."))?;
    assert!(empty.contains("held on host remote-owner-host"), "{empty}");
    assert!(!empty.contains("no messages yet"), "{empty}");

    store.conn.execute(
        "INSERT INTO items(thread_id,id,body,seq) VALUES(?1,'old-1',?2,1)",
        rusqlite::params![
            remote_id,
            json!({"id":"old-1","threadId":remote_id,"kind":"assistant","text":"STALE REPLY","state":"complete"}).to_string()
        ],
    )?;
    let stale = with_mentioned_context(&store, &caller, &format!("See [r](thread:{remote_id})."))?;
    assert!(stale.contains("held on host remote-owner-host"), "{stale}");
    assert!(!stale.contains("STALE REPLY"), "{stale}");
    assert!(
        stale.contains(&format!("read_thread with id={remote_id}")),
        "{stale}"
    );
    Ok(())
}

#[test]
fn a_linked_answer_keeps_its_scope_after_its_decision_is_declared_again() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let asker = create(&mut store, "Asker")?;
    let need = |scope: &str| -> Result<DeclaredNeed> {
        Ok(serde_json::from_value(json!({
            "kind":"decision","url":format!("thread:{asker}"),"title":"Deploy",
            "question":"May I deploy?","options":["Yes","No"],
            "blocked_on":format!("Approve deploying to {scope}"),"context":format!("Deploy to {scope} only.")
        }))?)
    };
    store.declare_needs(&asker, None, &[need("staging")?])?;
    let asked = store
        .needs_human(Some(&asker))?
        .into_iter()
        .find(|need| need.title == "Deploy")
        .and_then(|need| need.question)
        .expect("the decision's question item");
    let q1 = asked["id"].as_str().unwrap_or_default().to_owned();
    let field = asked["request"]["questions"][0]["id"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    store.answer_question(
        &asker,
        &q1,
        std::collections::BTreeMap::from([(
            field,
            serde_json::from_value(json!({"selected":["Yes"]}))?,
        )]),
    )?;
    store.declare_needs(&asker, None, &[need("production")?])?;

    let context = referenced_context(&store, &caller, &[(&asker, &format!("[ok](item:{q1})"))])?;
    assert!(context.contains(
        "Blocked on: Approve deploying to staging\nContext: Deploy to staging only.\nQuestion: May I deploy?"
    ), "{context}");
    assert!(context.contains("Selected: Yes"));
    assert!(!context.contains("production"));
    assert!(!context.contains("no longer stored"));
    Ok(())
}

#[test]
fn linked_answers_name_their_pictures() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let caller = create(&mut store, "Caller")?;
    let asker = create(&mut store, "Asker")?;
    let picture = json!({"path":"/tmp/answers/rack.png","name":"rack.png","mediaType":"image/png"});
    let questions = json!([
        {"id":"q1","question":"Which rack?","context":"Pick one rack.","answer":{"selected":[],"text":"","attachments":[picture]}},
        {"id":"q2","question":"Why?","context":"Explain.","answer":{"selected":[],"text":"Coolest one","attachments":[picture]}}
    ]);
    item(
        &mut store,
        &asker,
        json!({"id":"answer-racks","kind":"user","text":"","state":"complete","message":{"type":"answer","question":"racks","via":"needs_you","questions":questions}}),
    )?;
    let context = referenced_context(&store, &caller, &[(&asker, "[a](item:racks)")])?;
    assert_eq!(
        context
            .matches("Attachment: rack.png (image/png) at /tmp/answers/rack.png on the linked thread's host; view_image reads a picture there.")
            .count(),
        2
    );
    assert!(context.contains("Answer: Coolest one\nAttachment: rack.png"));
    item(
        &mut store,
        &asker,
        json!({"id":"shot-1","kind":"user","text":"See the rack","state":"complete","attachments":[picture]}),
    )?;
    let context = referenced_context(&store, &caller, &[(&asker, "[s](item:shot-1)")])?;
    assert!(
        context.contains("See the rack\nAttachment: rack.png (image/png) at /tmp/answers/rack.png")
    );
    Ok(())
}

#[test]
fn a_threads_request_stores_its_linked_items_once_for_every_build() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let worker = create(&mut store, "Worker")?;
    let captain = create(&mut store, "Captain")?;
    item(
        &mut store,
        &captain,
        json!({"id":"grant-1","kind":"user","text":"Commit and push; never merge.","state":"complete"}),
    )?;
    let (queued, _) = store.enqueue_request(
        &worker,
        "Ship step 2 under [the grant](item:grant-1).".into(),
        vec![],
        vec![],
        Caller::Thread {
            thread: captain.clone(),
        },
        None,
    )?;
    assert!(queued.prompt.starts_with(&format!(
        "Ship step 2 under [the grant](item:grant-1).{QUOTED_HEADING}\n\nReferenced item by Principal"
    )));
    assert_eq!(
        queued
            .prompt
            .matches("Commit and push; never merge.")
            .count(),
        1
    );
    let Some(crate::message::Message::Request { text, .. }) = &queued.message else {
        panic!("a thread's request is typed as one");
    };
    assert_eq!(text, &queued.prompt);

    let model = crate::message::queued_prompt(&store, &queued)?;
    assert_eq!(model.matches("Commit and push; never merge.").count(), 1);
    assert_eq!(model.matches("Referenced item by").count(), 1);
    Ok(())
}

#[test]
fn a_peer_event_stores_its_linked_items_once_for_every_build() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let worker = create(&mut store, "Worker")?;
    let captain = create(&mut store, "Captain")?;
    item(
        &mut store,
        &captain,
        json!({"id":"grant-1","kind":"user","text":"Commit and push; never merge.","state":"complete"}),
    )?;
    let event = store.post_peer(
        &worker,
        &captain,
        None,
        PeerKind::Message,
        "Grant arrived: [grant](item:grant-1).",
    )?;
    assert!(event.text.contains("Commit and push; never merge."));
    let (events, item) = store.take_peers(&worker, None)?;
    assert_eq!(events[0].text, event.text);
    let model = serde_json::to_string(&item.expect("a model item for the batch"))?;
    assert_eq!(model.matches("Commit and push; never merge.").count(), 1);
    Ok(())
}

#[test]
fn stored_item_context_is_limited_to_what_the_recipient_may_read() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let _deny_mod = crate::modules::register_for_hosts(&[&store.host], Arc::new(DenyTitledThreads));
    let restricted = create(&mut store, RESTRICTED_TITLE)?;
    let captain = create(&mut store, "Captain")?;
    item(
        &mut store,
        &captain,
        json!({"id":"note-1","kind":"assistant","text":"PRIVATE NOTE","state":"complete"}),
    )?;
    let text = "See [note](item:note-1).";
    let stored = with_linked_items(&store, &captain, Some(&restricted), text, REFERENCED_BYTES)?;
    assert!(stored.contains(&format!(
        "Referenced item note-1 of thread {captain} is not available to the recipient."
    )));
    assert!(!stored.contains("PRIVATE NOTE"));
    let forwarded = with_linked_items(&store, &captain, None, text, REFERENCED_BYTES)?;
    assert!(forwarded.contains("PRIVATE NOTE"));
    assert_eq!(
        with_linked_items(&store, &captain, None, &forwarded, REFERENCED_BYTES)?,
        forwarded
    );
    Ok(())
}

#[test]
fn a_workers_result_stores_the_items_it_links() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let captain = create(&mut store, "Captain")?;
    let worker = create(&mut store, "Worker")?;
    let (message, _) = store.enqueue_request(
        &worker,
        "Review the branch.".into(),
        vec![],
        vec![],
        Caller::Thread {
            thread: captain.clone(),
        },
        None,
    )?;
    store.event(&json!({"kind":"modelItem","threadId":worker,"item":{"type":"message","id":message.id,"role":"user","content":[{"type":"input_text","text":"Review the branch."}]}}))?;
    store.event(&json!({"kind":"status","threadId":worker,"status":"running","turn":true}))?;
    item(
        &mut store,
        &worker,
        json!({"id":"review-1","kind":"assistant","text":"No blocking findings.","state":"complete"}),
    )?;
    item(
        &mut store,
        &worker,
        json!({"id":"final","kind":"assistant","text":"Done; see [the review](item:review-1).","state":"complete"}),
    )?;
    store.event(&json!({"kind":"status","threadId":worker,"status":"idle"}))?;

    let (events, item) = store.take_peers(&captain, None)?;
    assert_eq!(events.len(), 1);
    assert!(
        events[0]
            .text
            .starts_with("Done; see [the review](item:review-1).")
    );
    assert!(events[0].text.contains("No blocking findings."));
    let model = serde_json::to_string(&item.expect("a model item for the result"))?;
    assert_eq!(model.matches("No blocking findings.").count(), 1);
    Ok(())
}

#[test]
fn links_inside_quoted_items_are_never_expanded() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let captain = create(&mut store, "Captain")?;
    let worker = create(&mut store, "Worker")?;
    let secret = create(&mut store, "Secret plans")?;
    message(&mut store, &secret, "assistant", 1, "SECRET PLAN TEXT")?;
    let page_text =
        format!("Use cache, see [plans](thread:{secret}) and [n](item:{secret}/assistant-1)");
    item(
        &mut store,
        &captain,
        json!({"id":"page-1","kind":"user","text":format!("From quiz.html: {page_text}"),"state":"complete","message":{"type":"text","text":format!("From quiz.html: {page_text}"),"page":{"path":"quiz.html","sha256":"0123456789abcdef","text":page_text}}}),
    )?;
    let (queued, _) = store.enqueue_request(
        &worker,
        "Act on [the reply](item:page-1).".into(),
        vec![],
        vec![],
        Caller::Thread {
            thread: captain.clone(),
        },
        None,
    )?;
    assert!(queued.prompt.contains("Reply from page `quiz.html`"));
    let model = crate::message::queued_prompt(&store, &queued)?;
    assert!(!model.contains("SECRET PLAN TEXT"), "{model}");
    assert!(!model.contains("Referenced thread \"Secret plans\""));

    let event = store.post_peer(
        &worker,
        &captain,
        None,
        PeerKind::Message,
        "Also [the reply](item:page-1).",
    )?;
    assert!(event.text.contains("Reply from page `quiz.html`"));
    let (_, item) = store.take_peers(&worker, None)?;
    let model = serde_json::to_string(&item.expect("a model item for the batch"))?;
    assert!(!model.contains("SECRET PLAN TEXT"));
    Ok(())
}

#[test]
fn quoted_links_stay_inert_for_every_reader_and_every_result_part() -> Result<()> {
    let data = tempfile::tempdir()?;
    let mut store = Store::open(data.path())?;
    let captain = create(&mut store, "Captain")?;
    let worker = create(&mut store, "Worker")?;
    let secret = create(&mut store, "Secret plans")?;
    message(&mut store, &secret, "assistant", 1, "SECRET PLAN TEXT")?;
    let page_text = format!("Use cache, see [plans](thread:{secret})");
    item(
        &mut store,
        &worker,
        json!({"id":"page-1","kind":"user","text":format!("From quiz.html: {page_text}"),"state":"complete","message":{"type":"text","text":format!("From quiz.html: {page_text}"),"page":{"path":"quiz.html","sha256":"0123456789abcdef","text":page_text}}}),
    )?;
    let (message_row, _) = store.enqueue_request(
        &worker,
        "Pick a cache.".into(),
        vec![],
        vec![],
        Caller::Thread {
            thread: captain.clone(),
        },
        None,
    )?;
    store.event(&json!({"kind":"modelItem","threadId":worker,"item":{"type":"message","id":message_row.id,"role":"user","content":[{"type":"input_text","text":"Pick a cache."}]}}))?;
    store.event(&json!({"kind":"status","threadId":worker,"status":"running","turn":true}))?;
    let filler = "word ".repeat(13_000);
    item(
        &mut store,
        &worker,
        json!({"id":"final","kind":"assistant","text":format!("{filler}\nThe user chose [this](item:page-1)."),"state":"complete"}),
    )?;
    store.event(&json!({"kind":"status","threadId":worker,"status":"idle"}))?;

    let (events, item) = store.take_peers(&captain, None)?;
    assert!(events.len() > 1, "the result spans parts");
    assert!(
        events
            .iter()
            .all(|event| !event.text.contains(&format!("](thread:{secret})")))
    );
    assert!(
        events
            .iter()
            .any(|event| event.text.contains(&format!("] (thread:{secret})")))
    );
    let model = serde_json::to_string(&item.expect("a model item for the result"))?;
    assert!(!model.contains("SECRET PLAN TEXT"));
    Ok(())
}
