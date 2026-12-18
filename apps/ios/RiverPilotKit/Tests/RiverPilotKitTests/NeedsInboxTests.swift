import Foundation
import Testing

@testable import RiverPilotKit

/// The cross-thread inbox: what it lists, in what order, under which chip.
struct NeedsInboxTests {
    private func at(_ minutesAgo: Int) -> String {
        Date(timeIntervalSince1970: 1_800_000_000 - Double(minutesAgo) * 60).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private func question(_ id: String, thread: String = "t", minutesAgo: Int = 5, state: ItemState = .pending) -> Item {
        Item(
            id: id, threadId: thread, kind: .question, text: "Which one?", state: state,
            request: ItemRequest(id: id, question: true, questions: [Question(id: id, question: "Which one, \(id)?", options: ["A", "B"], multiple: false)]),
            at: at(minutesAgo))
    }

    private func approval(_ id: String, thread: String = "t", minutesAgo: Int = 5, request: String? = nil) -> Item {
        Item(
            id: id, threadId: thread, kind: .approval, text: "rm -rf build", state: .pending,
            request: ItemRequest(id: request ?? id, question: false), at: at(minutesAgo))
    }

    private func host(
        _ id: String = "h", items: [Item], threads: [RiverPilotThread] = [RiverPilotThread(id: "t", title: "Thread", warp: "w")],
        online: Bool = true
    ) -> HostState {
        HostState(
            id: id, name: "Mac \(id)", online: online, lastSeen: Date(), snapshot: Snapshot(threads: threads, items: items),
            warps: [Warp(id: "w", name: "Payments", color: 3)], questionBatches: true, syncGeneration: 1)
    }

    private func pull(_ id: String, priority: String? = nil, minutesAgo: Int = 5, ready: Bool = true, dismissed: Bool? = nil) -> NeedRow {
        NeedRow(
            id: id, kind: "pr_approval", title: "Merge \(id)", url: "https://example.com/pull/\(id)", threadId: "t",
            since: at(minutesAgo), dismissed: dismissed, version: "1", declaredKind: "pr_approval", priority: priority,
            pr: NeedPullRequest(url: "https://example.com/pull/\(id)", number: 7, title: "PR \(id)", checks: "passed", readyToMerge: ready))
    }

    private func action(_ id: String, priority: String? = nil, minutesAgo: Int = 5) -> NeedRow {
        NeedRow(
            id: id, kind: "decision", title: "Do \(id)", threadId: "t", since: at(minutesAgo), version: "1", declaredKind: "action",
            action: "Rotate the key", priority: priority, body: "1. Open the page")
    }

    @Test func ranksByPriorityThenByHowLongItWaited() {
        let hosts = [host(items: [question("q", minutesAgo: 9), approval("a", minutesAgo: 1), question("q-old", minutesAgo: 30)])]
        let needs = ["h": [pull("ordinary"), pull("urgent", priority: "p0", minutesAgo: 3), action("later", priority: "p3", minutesAgo: 600), action("soon", priority: "p1", minutesAgo: 60)]]
        let rows = NeedsInbox.rows(hosts: hosts, needs: needs)
        #expect(rows.map(\.priority) == [.p0, .p0, .p1, .p1, .p1, .p2, .p3])
        // P0: the approval holds a tool call, and the host called a pull request urgent; the older goes first.
        #expect(rows.prefix(2).map(\.id) == ["h/t/need:urgent", "h/t/a"])
        // P1: the action from an hour ago, then the questions, oldest first.
        #expect(rows[2...4].map(\.id) == ["h/t/need:soon", "h/t/q-old", "h/t/q"])
        #expect(rows.last?.id == "h/t/need:later")
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test func aRowThatDescribesAnItemIsDrawnOnceWithWhatItAdds() {
        let hosts = [host(items: [question("q"), approval("a", request: "req")])]
        let needs = [
            "h": [
                NeedRow(id: "n1", kind: "decision", title: "Pick", threadId: "t", questionId: "q", context: "Two ways to go.", priority: "p0"),
                NeedRow(id: "n2", kind: "approval", title: "Approve", threadId: "t", itemId: "req", priority: "p3"),
                // Its item is no longer pending: the snapshot is newer than the list.
                NeedRow(id: "n3", kind: "question", title: "Gone", threadId: "t", itemId: "answered"),
            ]
        ]
        let rows = NeedsInbox.rows(hosts: hosts, needs: needs)
        #expect(rows.map(\.id) == ["h/t/q", "h/t/a"])
        #expect(rows[0].priority == .p0 && rows[0].context == "Two ways to go.")
        #expect(rows[1].priority == .p3)
        #expect(NeedsInbox.count(hosts: hosts, needs: needs) == 2)
    }

    @Test func filtersByKindAndCountsEachChip() {
        let hosts = [host(items: [question("q"), approval("a")])]
        let decision = NeedRow(id: "d", kind: "decision", title: "Choose a region", threadId: "t", declaredKind: "decision")
        let failed = NeedRow(id: "f", kind: "pr_failed", title: "Checks failed", threadId: "t", pr: NeedPullRequest(checks: "failed"))
        let rows = NeedsInbox.rows(hosts: hosts, needs: ["h": [pull("p"), failed, action("x"), decision]])
        #expect(NeedsInbox.filtered(rows, by: .all).count == 6)
        #expect(NeedsInbox.filtered(rows, by: .questions).map(\.id).sorted() == ["h/t/need:d", "h/t/q"])
        #expect(NeedsInbox.filtered(rows, by: .approvals).map(\.id) == ["h/t/a"])
        #expect(NeedsInbox.filtered(rows, by: .pullRequests).map(\.id).sorted() == ["h/t/need:f", "h/t/need:p"])
        #expect(NeedsInbox.filtered(rows, by: .actions).map(\.id) == ["h/t/need:x"])
        #expect(NeedsInbox.counts(rows) == [.all: 6, .questions: 2, .approvals: 1, .pullRequests: 2, .actions: 1])
        #expect(NeedsInbox.counts([])[.questions] == nil)
    }

    @Test func listsEveryComputerAndSaysWhichIsOutOfReach() {
        let hosts = [host("one", items: [question("q")]), host("two", items: [approval("a")], online: false)]
        let rows = NeedsInbox.rows(hosts: hosts, needs: ["two": [pull("p")], "gone": [pull("stray")]])
        #expect(rows.map(\.hostId) == ["two", "one", "two"])
        #expect(rows.filter { !$0.online }.count == 2)
        #expect(rows.first?.warpName == "Payments" && rows.first?.warpColor == 3)
        #expect(rows.first?.threadTitle == "Thread" && rows.first?.hostName == "Mac two")
    }

    @Test func leavesOutWhatIsDismissedSettledOrOfAThreadThatIsGone() {
        let hosts = [host(items: [question("q"), question("stray", thread: "deleted"), question("old", state: .resolved)])]
        let needs = ["h": [pull("p"), pull("aside", dismissed: true), action("x")]]
        #expect(NeedsInbox.rows(hosts: hosts, needs: needs).map(\.id).sorted() == ["h/t/need:p", "h/t/need:x", "h/t/q"])
        #expect(NeedsInbox.count(hosts: hosts, needs: needs) == 3)
        let settled: Set = ["h/t/need:p", "h/t/q"]
        #expect(NeedsInbox.rows(hosts: hosts, needs: needs, settled: settled).map(\.id) == ["h/t/need:x"])
        #expect(NeedsInbox.count(hosts: hosts, needs: needs, settled: settled) == 1)
        #expect(NeedsInbox.count(hosts: [HostState(id: "bare", name: "Bare", online: true, lastSeen: Date())], needs: ["bare": [pull("p")]]) == 0)
    }

    @Test func theCountMatchesTheRows() {
        let hosts = [host("one", items: [question("q"), approval("a", request: "req")]), host("two", items: [])]
        let needs = [
            "one": [NeedRow(id: "n", kind: "approval", title: "", threadId: "t", itemId: "req"), pull("p"), action("x")],
            "two": [NeedRow(id: "d", kind: "decision", title: "", threadId: "t", questionId: "not-here")],
        ]
        #expect(NeedsInbox.count(hosts: hosts, needs: needs) == NeedsInbox.rows(hosts: hosts, needs: needs).count)
        #expect(NeedsInbox.count(hosts: hosts) == 2)
    }

    @Test func focusMovesToTheNextRequestOnceOneIsAnswered() {
        let old = ["a", "b", "c", "d"]
        #expect(NeedsInbox.advance(from: "b", old: old, new: old) == "b", "still waiting: it stays")
        #expect(NeedsInbox.advance(from: "b", old: old, new: ["a", "c", "d"]) == "c")
        #expect(NeedsInbox.advance(from: "b", old: old, new: ["a", "d"]) == "d", "the next one left too")
        #expect(NeedsInbox.advance(from: "d", old: old, new: ["a", "b", "c"]) == "c", "the last one: back to the one before")
        #expect(NeedsInbox.advance(from: "a", old: ["a"], new: []) == nil)
        #expect(NeedsInbox.advance(from: "x", old: old, new: ["c", "d"]) == "c")
        #expect(NeedsInbox.step(from: "b", by: 1, in: old) == "c")
        #expect(NeedsInbox.step(from: "b", by: -1, in: old) == "a")
        #expect(NeedsInbox.step(from: "a", by: -1, in: old) == nil)
        #expect(NeedsInbox.step(from: "d", by: 1, in: old) == nil)
    }

    @Test func readsTheHostsReplyAndSkipsARowItCannotRead() throws {
        let reply: JSONValue = [
            "total": 3,
            "needs": [
                [
                    "id": "n1", "kind": "pr_approval", "title": "Merge it", "url": "https://example.com/pull/7", "threadId": "t",
                    "threadTitle": "Thread", "since": "2026-01-01T00:00:00Z", "dismissed": false, "version": "4", "legacy": false,
                    "retired": false, "memory": false, "declaredKind": "pr_approval", "priority": "p1",
                    "pr": ["url": "https://example.com/pull/7", "number": 7, "title": "Fix", "state": "OPEN", "isDraft": false, "checks": "passed", "reviewDecision": nil, "readyToMerge": true],
                ],
                ["id": "n2", "kind": "decision", "title": "Rotate", "url": "", "threadId": "t", "action": "Rotate the key", "body": "Steps", "due": "2026-01-02T00:00:00Z"],
                ["kind": "decision"],
            ],
        ]
        let needs = try reply.decode(NeedsReply.self)
        #expect(needs.total == 3 && needs.needs.map(\.id) == ["n1", "n2"])
        #expect(needs.needs[0].pr?.number == 7 && needs.needs[0].pr?.readyToMerge == true)
        #expect(needs.needs[0].pr?.badges.map(\.text) == ["Checks passed"])
        #expect(needs.needs[0].pullRequestURL == "https://example.com/pull/7")
        #expect(needs.needs[1].pullRequestURL == nil && needs.needs[1].action == "Rotate the key")
        #expect(NeedPriority(word: "p0") == .p0 && NeedPriority(word: "urgent") == nil && NeedPriority.p3.label == "P3")
    }

    @Test func explainAsksAboutTheQuestionInWords() {
        #expect(NeedsInbox.explainPrompt("Squash or rebase?").contains("\"Squash or rebase?\""))
    }
}

/// The sample computer serves the inbox: a question and an approval in two
/// threads, a pull request to merge and something to do by hand.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SampleNeedsTests {
    private let host = SampleComputer.hostId

    private func store() async throws -> ThreadStore {
        let computer = SampleComputer(name: "Sample computer", replyDelay: .milliseconds(20))
        let wss = try #require(computer.pairing.wss)
        let opener = try DirectOpener(url: wss.url, transport: computer.opener, key: SoftwareDeviceKey(), pin: wss.pin)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        store.start()
        try #require(await eventually { store.host(host)?.syncGeneration == 1 })
        return store
    }

    private func needs(_ store: ThreadStore) async throws -> [NeedRow] {
        try await store.call(host: host, "needs").decode(NeedsReply.self).needs
    }

    @Test func theInboxShowsEveryKindAcrossThreads() async throws {
        let store = try await store()
        defer { store.stop() }
        let rows = NeedsInbox.rows(hosts: store.hosts, needs: [host: try await needs(store)])
        #expect(rows.map(\.filter) == [.approvals, .pullRequests, .questions, .actions])
        #expect(rows.map(\.priority) == [.p0, .p1, .p1, .p3])
        #expect(Set(rows.map(\.threadId)).count == 4)
        #expect(rows.allSatisfy { $0.warpName != nil && $0.online })
        #expect(NeedsInbox.count(hosts: store.hosts) == 2, "before the list is asked for: the question and the approval")
        #expect(NeedsInbox.count(hosts: store.hosts, needs: [host: try await needs(store)]) == 4)
    }

    @Test func mergingAndMarkingDoneSettleTheirNeeds() async throws {
        let store = try await store()
        defer { store.stop() }
        _ = try await store.call(
            host: host, "merge_pr", args: ["url": .string(SampleContent.mergeURL), "threadId": .string(SampleContent.rocks), "method": "squash"])
        #expect(try await needs(store).map(\.id) == [SampleContent.playersNeed])
        _ = try await store.call(
            host: host, "act",
            args: ["action": ["action": "complete_need", "id": .string(SampleContent.playtest), "need": .string(SampleContent.playersNeed), "version": "1"]])
        #expect(try await needs(store).isEmpty)
        await #expect(throws: (any Error).self) {
            _ = try await store.call(
                host: host, "act", args: ["action": ["action": "dismiss_need", "id": .string(SampleContent.playtest), "need": .string(SampleContent.playersNeed)]])
        }
    }
}
