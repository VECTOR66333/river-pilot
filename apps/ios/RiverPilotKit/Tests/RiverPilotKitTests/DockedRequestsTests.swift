import Foundation
import Testing

@testable import RiverPilotKit

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct DockedRequestsTests {
    private func questionItem(
        id: String,
        threadId: String = "t1",
        text: String = "Which checkpoint should we use?",
        options: [String] = ["Step 48,000", "Step 46,000"],
        extraQuestions: [Question] = [],
        state: ItemState = .pending,
        seq: Int? = nil,
        at: String? = nil
    ) -> Item {
        let questions = [Question(id: "\(id)-q1", question: text, options: options, multiple: false, answer: nil)] + extraQuestions
        return Item(
            id: id,
            seq: seq,
            threadId: threadId,
            kind: .question,
            text: text,
            state: state,
            request: ItemRequest(id: id, question: true, questions: questions, dismissed: nil),
            at: at
        )
    }

    private func approvalItem(
        id: String,
        threadId: String = "t1",
        command: String = "python tools/publish.py reports/step-48000.html",
        state: ItemState = .pending,
        seq: Int? = nil,
        at: String? = nil
    ) -> Item {
        Item(
            id: id,
            seq: seq,
            threadId: threadId,
            kind: .approval,
            text: command,
            state: state,
            request: ItemRequest(id: id, question: false, questions: nil, dismissed: nil),
            at: at
        )
    }

    @Test func pendingMergesSnapshotAndTranscriptOldestFirstWithoutDuplicates() {
        let qOld = questionItem(id: "q-old", seq: 10, at: "2026-12-16T10:00:00Z")
        let apMid = approvalItem(id: "ap-mid", seq: 11, at: "2026-12-16T10:01:00Z")
        let qNew = questionItem(id: "q-new", seq: 12, at: "2026-12-16T10:02:00Z")
        let resolved = questionItem(id: "q-done", state: .resolved, seq: 9, at: "2026-12-16T09:59:00Z")
        let otherThread = questionItem(id: "q-other", threadId: "t2", seq: 1, at: "2026-12-16T09:00:00Z")

        let snapshot = Snapshot(items: [qNew, resolved, otherThread, qOld])
        let shown: ArraySlice<TranscriptEntry> = [
            .item(qOld), // duplicate of snapshot item
            .item(apMid), // only in loaded transcript so far
            .item(resolved),
        ]

        let pending = DockedRequests.pending(threadID: "t1", snapshot: snapshot, shown: shown)
        #expect(pending.map(\.id) == ["q-old", "ap-mid", "q-new"])
    }

    @Test func pendingTieBreaksDeterministicallyBySeqThenID() {
        let b = questionItem(id: "b", seq: 20, at: "2026-12-16T10:00:00Z")
        let a = questionItem(id: "a", seq: 20, at: "2026-12-16T10:00:00Z")
        let earlierSeq = approvalItem(id: "z", seq: 15, at: "2026-12-16T10:00:00Z")

        let pending = DockedRequests.pending(
            threadID: "t1",
            snapshot: Snapshot(items: [b, a, earlierSeq]),
            shown: []
        )
        #expect(pending.map(\.id) == ["z", "a", "b"])
    }

    @Test func resolveSelectionSteppingAndComposerTarget() throws {
        let first = questionItem(id: "q1", at: "2026-12-16T10:00:00Z")
        let second = approvalItem(id: "ap2", at: "2026-12-16T10:01:00Z")
        let third = questionItem(id: "q3", at: "2026-12-16T10:02:00Z")
        let pending = [first, second, third]

        #expect(DockedRequests.resolve(pending: [], selectedID: nil, isCollapsed: false) == nil)

        // Default chooses oldest and targets composer while expanded.
        let initial = try #require(DockedRequests.resolve(pending: pending, selectedID: nil, isCollapsed: false))
        #expect(initial.index == 0)
        #expect(initial.current.id == "q1")
        #expect(!initial.hasPrevious && initial.hasNext)
        #expect(initial.composerTarget?.id == "q1")
        #expect(DockedRequests.steppedID(from: initial, delta: -1) == "q1")
        #expect(DockedRequests.steppedID(from: initial, delta: 1) == "ap2")

        // Stepping to middle stays pinned even when selectedID is explicitly passed.
        let middle = try #require(DockedRequests.resolve(pending: pending, selectedID: "ap2", isCollapsed: false))
        #expect(middle.index == 1)
        #expect(middle.hasPrevious && middle.hasNext)
        #expect(DockedRequests.steppedID(from: middle, delta: 1) == "q3")
        #expect(DockedRequests.steppedID(from: middle, delta: -1) == "q1")

        // Collapsed returns nil composerTarget so the composer reverts to normal Message… mode.
        let collapsed = try #require(DockedRequests.resolve(pending: pending, selectedID: "q3", isCollapsed: true))
        #expect(collapsed.index == 2)
        #expect(collapsed.hasPrevious && !collapsed.hasNext)
        #expect(collapsed.composerTarget == nil)
        #expect(DockedRequests.steppedID(from: collapsed, delta: 1) == "q3")

        // If the selected request resolved, resolve falls back cleanly to the oldest remaining item.
        let fallback = try #require(DockedRequests.resolve(pending: [first, third], selectedID: "ap2", isCollapsed: false))
        #expect(fallback.index == 0)
        #expect(fallback.current.id == "q1")
    }

    @Test func previewTextFormatsQuestionsApprovalsAndFallbacks() {
        let mdQuestion = questionItem(
            id: "q-md",
            text: "\n  Promote **api-service** to `staging` now?\nSecond line detail"
        )
        #expect(DockedRequests.previewText(for: mdQuestion) == "Promote api-service to staging now?")

        let blankQuestion = questionItem(id: "q-empty", text: "   \n  ")
        #expect(DockedRequests.previewText(for: blankQuestion) == "Waiting on you")

        let approval = approvalItem(id: "ap", command: "git push --force-with-lease origin feat\necho done")
        #expect(DockedRequests.previewText(for: approval) == "Approve: git push --force-with-lease origin feat")

        let blankApproval = approvalItem(id: "ap-empty", command: "  \n ")
        #expect(DockedRequests.previewText(for: blankApproval) == "Needs your approval")
    }

    @Test func singleQuestionDetectsOnlyOneQuestionBatches() {
        let single = questionItem(id: "q1")
        #expect(single.singleQuestion?.id == "q1-q1")

        let multi = questionItem(
            id: "q2",
            extraQuestions: [Question(id: "q2-q2", question: "Second?", options: ["Yes", "No"], multiple: false, answer: nil)]
        )
        #expect(multi.singleQuestion == nil)

        let approval = approvalItem(id: "ap1")
        #expect(approval.singleQuestion == nil)
    }

    @Test func collapsingPersistsPerThreadWithoutMarkingUnsentWorkAndResetsWhenCleared() async throws {
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        socket.responder = FakeHost.responder()
        opener.enqueue(socket)
        let relay = RelayClient(connector: opener, timing: storeTiming)
        let store = ThreadStore(relay: relay)
        store.start()
        defer { store.stop() }

        try #require(await eventually { store.connection == .open })
        socket.deliver(FakeHost.hostsFrame)
        try #require(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })

        let reviewKey = ThreadKey(host: Fixtures.mac, thread: Fixtures.review)
        let janitorKey = ThreadKey(host: Fixtures.mac, thread: Fixtures.janitor)

        // Collapse on review; janitor stays expanded independently.
        store.editComposer(reviewKey).isDockedCollapsed = true
        store.editComposer(reviewKey).selectedDockedRequestID = "q-extra"
        #expect(store.composers[reviewKey]?.isDockedCollapsed == true)
        #expect(store.composers[reviewKey]?.hasUnsentWork == false)
        #expect(store.composers[janitorKey]?.isDockedCollapsed != true)

        // Emit a second pending approval on review, then resolve only that approval:
        // review still has its original pending question, so collapse stays true while selected clears.
        let extraApproval: JSONValue = [
            "id": "q-extra", "threadId": .string(Fixtures.review), "kind": "approval",
            "text": "echo hi", "state": "pending", "seq": 900,
            "request": ["id": "req-extra", "question": false],
        ]
        socket.deliver([
            "type": "event", "host": .string(Fixtures.mac), "event": "river-pilot-event",
            "payload": ["kind": "item", "threadId": .string(Fixtures.review), "item": extraApproval],
        ])
        try #require(await eventually {
            store.host(Fixtures.mac)?.snapshot?.items.contains { $0.id == "q-extra" && $0.isPendingRequest } == true
        })
        #expect(store.composers[reviewKey]?.isDockedCollapsed == true)
        #expect(store.composers[reviewKey]?.selectedDockedRequestID == "q-extra")

        let resolvedExtra: JSONValue = [
            "id": "q-extra", "threadId": .string(Fixtures.review), "kind": "approval",
            "text": "echo hi", "state": "resolved", "seq": 900,
            "request": ["id": "req-extra", "question": false],
        ]
        socket.deliver([
            "type": "event", "host": .string(Fixtures.mac), "event": "river-pilot-event",
            "payload": ["kind": "item", "threadId": .string(Fixtures.review), "item": resolvedExtra],
        ])
        try #require(await eventually { store.composers[reviewKey]?.selectedDockedRequestID == nil })
        #expect(store.composers[reviewKey]?.isDockedCollapsed == true, "still has another pending request")

        // Now resolve the remaining pending approval on janitor after collapsing it:
        // once a thread has zero pending requests left, collapse resets so future turns start expanded.
        store.editComposer(janitorKey).isDockedCollapsed = true
        let janitorPending = try #require(
            store.host(Fixtures.mac)?.snapshot?.items.first { $0.threadId == Fixtures.janitor && $0.isPendingRequest }
        )
        var janitorResolved = janitorPending
        janitorResolved.state = .resolved
        let resolvedPayload = RuntimeEvent(kind: "item", threadId: Fixtures.janitor, item: janitorResolved)
        socket.deliver([
            "type": "event", "host": .string(Fixtures.mac), "event": "river-pilot-event",
            "payload": try JSONValue(encoding: resolvedPayload),
        ])
        try #require(await eventually { store.composers[janitorKey]?.isDockedCollapsed == false })
        #expect(store.composers[janitorKey]?.selectedDockedRequestID == nil)
    }

    @Test func questionDraftsStayIsolatedAcrossSteppingCollapsingAndAsyncClear() {
        let session = ComposerSession()
        session.draft.text = "normal steer draft"

        // Type independent written answers for two single-question requests A and B.
        var draftA = session.questionDraft(for: "req-a")
        let sessionA = draftA.generation
        let updatedA = draftA.update("answer for A", from: sessionA)
        #expect(updatedA)
        session.setQuestionDraft(draftA, for: "req-a")

        var draftB = session.questionDraft(for: "req-b")
        let sessionB = draftB.generation
        let updatedB = draftB.update("answer for B", from: sessionB)
        #expect(updatedB)
        session.setQuestionDraft(draftB, for: "req-b")

        // Stepping A -> B -> A and collapsing never leaks text across targets.
        #expect(session.draft.text == "normal steer draft")
        #expect(session.questionDraft(for: "req-a").text == "answer for A")
        #expect(session.questionDraft(for: "req-b").text == "answer for B")
        #expect(session.hasUnsentWork)
        #expect(session.recoveryText.contains("answer for A"))
        #expect(session.recoveryText.contains("answer for B"))

        // Async clear verifies both request ID and session generation, leaving A and normal draft intact.
        #expect(!session.clearQuestionDraftIfUnchanged(for: "req-b", session: sessionB + 1, matchingTrimmed: "answer for B"))
        #expect(session.questionDraft(for: "req-b").text == "answer for B")
        #expect(session.clearQuestionDraftIfUnchanged(for: "req-b", session: sessionB, matchingTrimmed: "answer for B"))
        #expect(session.questionDraft(for: "req-b").isEmpty)
        #expect(session.questionDraft(for: "req-b").generation != sessionB)
        #expect(session.questionDraft(for: "req-a").text == "answer for A")
        #expect(session.draft.text == "normal steer draft")

        // Resolving req-a after it was submitted clears its draft and batch step while keeping normal draft untouched.
        _ = session.beginSubmission(for: "req-a", submittedText: "answer for A")
        session.setQuestionStep(1, for: "req-a")
        #expect(session.questionStep(for: "req-a") == 1)
        session.prunePendingRequests(keeping: [])
        #expect(session.questionDraft(for: "req-a").isEmpty)
        #expect(session.questionStep(for: "req-a") == 0)
        #expect(session.draft.text == "normal steer draft")
    }

    @Test func resolutionPruningPreservesNewerUnsentEditsInBothEventOrderings() throws {
        let attachment = Attachment(path: "/tmp/note.txt", name: "note.txt", mediaType: "text/plain")

        // Ordering 1: RPC response arrives first, then resolution event.
        let s1 = ComposerSession()
        s1.draft.attachments = [attachment]
        var d1 = s1.questionDraft(for: "q1")
        let gen1 = d1.generation
        let d1Initial = d1.update("answer A", from: gen1)
        #expect(d1Initial)
        s1.setQuestionDraft(d1, for: "q1")
        _ = try #require(s1.beginSubmission(for: "q1", submittedText: "answer A"))
        // User edits while response is in flight.
        let d1Edited = d1.update("answer A, plus another requirement", from: gen1)
        #expect(d1Edited)
        s1.setQuestionDraft(d1, for: "q1")
        // RPC returns -> mismatch so clear refuses; then resolution event prunes and rescues into normal draft.
        #expect(!s1.clearQuestionDraftIfUnchanged(for: "q1", session: gen1, matchingTrimmed: "answer A"))
        s1.prunePendingRequests(keeping: [])
        #expect(s1.draft.text == "answer A, plus another requirement")
        #expect(s1.draft.attachments == [attachment])
        #expect(s1.questionDraft(for: "q1").isEmpty)

        // Ordering 2: Resolution event arrives before RPC response, and an existing normal draft is preserved too.
        let s2 = ComposerSession()
        s2.draft = ComposerDraft(text: "existing chat note", attachments: [attachment])
        var d2 = s2.questionDraft(for: "q2")
        let gen2 = d2.generation
        let d2Initial = d2.update("answer B", from: gen2)
        #expect(d2Initial)
        s2.setQuestionDraft(d2, for: "q2")
        _ = try #require(s2.beginSubmission(for: "q2", submittedText: "answer B"))
        let d2Edited = d2.update("answer B, revised", from: gen2)
        #expect(d2Edited)
        s2.setQuestionDraft(d2, for: "q2")
        // Resolution event arrives first -> merges newer unsent text without overwriting existing normal draft.
        s2.prunePendingRequests(keeping: [])
        #expect(s2.draft.text == "existing chat note\n\nanswer B, revised")
        #expect(s2.draft.attachments == [attachment])
        // Late RPC response arrives after retirement -> cannot clear anything.
        #expect(!s2.clearQuestionDraftIfUnchanged(for: "q2", session: gen2, matchingTrimmed: "answer B"))
        #expect(s2.draft.text == "existing chat note\n\nanswer B, revised")

        // Recovering unsent question text must not invalidate an in-flight attachment upload.
        let s3 = ComposerSession()
        var d3 = s3.questionDraft(for: "q3")
        let d3Ok = d3.update("unsent answer while uploading", from: d3.generation)
        #expect(d3Ok)
        s3.setQuestionDraft(d3, for: "q3")
        let finishUpload = try #require(s3.beginUpload())
        s3.prunePendingRequests(keeping: [])
        finishUpload(attachment)
        s3.endUpload()
        #expect(s3.draft.text == "unsent answer while uploading")
        #expect(s3.draft.attachments == [attachment])
    }

    @Test func retiredQuestionDraftRejectsStaleGenerationZeroCallbacksAfterPrune() throws {
        let session = ComposerSession()
        var staleDraft = session.questionDraft(for: "q-old")
        let initialGeneration = staleDraft.generation
        #expect(initialGeneration == 0)
        let staleUpdated = staleDraft.update("submitted text", from: initialGeneration)
        #expect(staleUpdated)
        session.setQuestionDraft(staleDraft, for: "q-old")
        _ = try #require(session.beginSubmission(for: "q-old", submittedText: "submitted text"))
        session.prunePendingRequests(keeping: [])
        #expect(!session.hasUnsentWork)

        // Stale UIKit/dictation writeback captured from generation 0 must not recreate a hidden draft.
        var late = session.questionDraft(for: "q-old")
        let lateAccepted = late.update("stale flush", from: initialGeneration)
        #expect(!lateAccepted)
        session.setQuestionDraft(staleDraft, for: "q-old")
        #expect(session.questionDraft(for: "q-old").isEmpty)
        #expect(!session.hasUnsentWork)
    }

    @Test func submissionStateSurvivesCollapseAndSteppingAndReconcilesOnSync() throws {
        let session = ComposerSession()

        // Begin an approval submission, then collapse and step to another request.
        let token = try #require(session.beginSubmission(for: "ap-1", allow: true))
        session.isDockedCollapsed = true
        session.selectedDockedRequestID = "q-2"

        // Re-expanding or stepping back still sees the in-flight lock and refuses duplicate submission.
        session.isDockedCollapsed = false
        session.selectedDockedRequestID = "ap-1"
        #expect(session.submission(for: "ap-1").isSending)
        #expect(session.submission(for: "ap-1").allow == true)
        #expect(session.beginSubmission(for: "ap-1", allow: false) == nil)

        // Unknown network failure while collapsed locks until host sync reconciles.
        session.isDockedCollapsed = true
        let needsResync = session.failApprovalSubmission(for: "ap-1", token: token, error: URLError(.timedOut))
        #expect(needsResync)
        #expect(session.submission(for: "ap-1").phase == .unknown)
        #expect(!session.submission(for: "ap-1").phase.canSubmit)

        // Host sync confirms ap-1 is still pending -> transitions to unconfirmed (retryable).
        session.prunePendingRequests(keeping: ["ap-1", "q-2"], reconcileUnknown: true)
        #expect(session.submission(for: "ap-1").phase == .unconfirmed)
        #expect(session.submission(for: "ap-1").phase.canSubmit)

        // Question failure stays attached to its request ID across collapse/expand and clears when resolved.
        let qToken = try #require(session.beginSubmission(for: "q-2"))
        #expect(session.submission(for: "q-2").isSending)
        session.failQuestionSubmission(for: "q-2", token: qToken)
        #expect(session.submission(for: "q-2").isQuestionFailed)
        session.prunePendingRequests(keeping: ["ap-1"])
        #expect(session.submission(for: "q-2").phase == .ready)
    }
}
