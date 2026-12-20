import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

/// A relay that says only what a test tells it to.
nonisolated final class ToldRelay: RelayTransport {
    let updates: AsyncStream<RelayUpdate>
    let tell: AsyncStream<RelayUpdate>.Continuation

    init() {
        (updates, tell) = AsyncStream<RelayUpdate>.makeStream()
    }

    func start() async {}
    func close() async {}
    func reconnectNow() async {}
    @MainActor var reply: (String) throws -> JSONValue = { _ in throw CancellationError() }
    @MainActor func call(host: String, _ name: String, args: JSONValue) async throws -> JSONValue { try reply(name) }
}

/// The Needs-you inbox against the sample computer, through the app's own store.
@MainActor
struct NeedsInboxTests {
    /// The sample's need to do by hand, as the kit's `SampleContent.playersNeed` names it.
    private let budgetNeed = "need-players"

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func sample() async throws -> (SampleMode, ThreadStore) {
        let sample = SampleMode()
        sample.enter()
        let store = try #require(sample.model?.store)
        try #require(await eventually { store.hasCurrentSnapshot(SampleComputer.hostId) })
        return (sample, store)
    }

    @Test func countsWhatTheStoreHoldsThenWhatEachComputerLists() async throws {
        let (sample, store) = try await sample()
        defer { sample.leave() }
        let center = NeedsCenter.of(store)
        #expect(center === NeedsCenter.of(store), "one center for a store")
        #expect(NeedsInboxView.needsCount(store: store) == 2, "the question and the approval, before any call")
        await center.refresh(store: store)
        #expect(NeedsInboxView.needsCount(store: store) == 4)
        let rows = center.rows(store: store)
        #expect(rows.map(\.filter) == [.approvals, .pullRequests, .questions, .actions])
        #expect(!center.loading)
    }

    /// One request taking another's place moves no snapshot and no count: the computer's own
    /// word that its needs changed is what asks for them again.
    @Test func aComputerSayingItsNeedsChangedAsksAgain() async throws {
        let relay = ToldRelay()
        let store = ThreadStore(relay: relay)
        store.start()
        relay.tell.yield(.state(.open))
        #expect(await eventually { store.connection == .open }, "the store still reads every update")
        let before = NeedsCenter.sources(store)
        relay.tell.yield(.event(host: "mac", event: "river-pilot-warps", payload: []))
        relay.tell.yield(.state(.connecting))
        #expect(await eventually { store.connection == .connecting })
        #expect(NeedsCenter.sources(store) == before, "another event asks for nothing")
        relay.tell.yield(.event(host: "mac", event: "river-pilot-needs-changed", payload: [:]))
        #expect(await eventually { NeedsCenter.sources(store) != before })
        #expect(store.hosts.isEmpty, "and nothing the store holds moved")
    }

    @Test func aNeedMarkedDoneLeavesAtOnceAndStaysGone() async throws {
        let (sample, store) = try await sample()
        defer { sample.leave() }
        let center = NeedsCenter.of(store)
        await center.refresh(store: store)
        let action = try #require(center.rows(store: store).first { $0.filter == .actions })
        try await center.complete(action, store: store)
        #expect(!center.rows(store: store).contains { $0.id == action.id }, "gone before its computer says so")
        #expect(await eventually { center.needs[SampleComputer.hostId]?.contains { $0.id == budgetNeed } == false })
        #expect(NeedsInboxView.needsCount(store: store) == 3)
        // Its computer no longer holds it: a second Done is refused, and nothing else leaves.
        await #expect(throws: (any Error).self) { try await center.complete(action, store: store) }
        #expect(NeedsInboxView.needsCount(store: store) == 3)
    }

    @Test func mergingSettlesThePullRequestNeed() async throws {
        let (sample, store) = try await sample()
        defer { sample.leave() }
        let center = NeedsCenter.of(store)
        await center.refresh(store: store)
        let pull = try #require(center.rows(store: store).first { $0.filter == .pullRequests })
        #expect(pull.row?.pr?.readyToMerge == true && store.host(pull.hostId)?.snapshot?.capabilities?.mergePr == true)
        await store.dashboard.refresh(store: store)
        let confirmation = try center.offer(pull, store: store)
        try await center.merge(confirmation, method: .squash, store: store)
        #expect(!center.rows(store: store).contains { $0.id == pull.id })
        #expect(await eventually { center.needs[SampleComputer.hostId]?.contains { $0.pr != nil } == false })
    }

    @Test(arguments: ["needs", "dashboard"])
    func cachedApprovalCannotOfferOrConfirmMergeAfterFailure(_ failure: String) async throws {
        let relay = ToldRelay()
        let url = "https://example.com/app/pull/7"
        let snapshot = Snapshot(threads: [RiverPilotThread(id: "t", title: "Fix")], capabilities: Capabilities(dashboard: true, mergePr: true))
        let row = NeedRow(id: "need", kind: "pr_approval", title: "Merge", threadId: "t", pr: NeedPullRequest(url: url, readyToMerge: true))
        let checked = Date().ISO8601Format()
        var fail = false
        var merges = 0
        relay.reply = { name in
            if fail && name == failure { throw CancellationError() }
            switch name {
            case "snapshot": return try JSONValue(encoding: snapshot)
            case "needs": return try JSONValue(encoding: NeedsReply(needs: [row]))
            case "dashboard": return [
                "prs": [["id": "pr", "url": .string(url), "threadId": "t", "threadTitle": "Fix", "title": "Fix", "state": "OPEN", "autoMerge": false, "lastCheckedAt": .string(checked)]],
                "history": [], "totalPRs": 1, "moreHistory": false, "truncated": false,
            ]
            case "merge_pr": merges += 1; return ["merged": true]
            default: throw CancellationError()
            }
        }
        let store = ThreadStore(relay: relay)
        store.start()
        defer { store.stop() }
        relay.tell.yield(.state(.open))
        relay.tell.yield(.hosts([HostInfo(id: "mac", name: "Mac", version: "test")]))
        try #require(await eventually { store.hasCurrentSnapshot("mac") })
        let center = NeedsCenter.of(store)
        await center.refresh(store: store)
        let need = try #require(center.rows(store: store).first)
        #expect(throws: DashboardError.self) { try center.offer(need, store: store) }
        await store.dashboard.refresh(store: store)
        let confirmation = try center.offer(need, store: store)
        fail = true
        await center.refresh(store: store)
        await store.dashboard.refresh(store: store)
        #expect(center.rows(store: store).first == need)
        #expect(throws: DashboardError.self) { try center.offer(need, store: store) }
        await #expect(throws: DashboardError.self) { try await center.merge(confirmation, method: .squash, store: store) }
        #expect(merges == 0)

        fail = false
        store.resync(host: "mac")
        try #require(await eventually { store.host("mac")?.syncGeneration == 2 })
        await center.refresh(store: store)
        await store.dashboard.refresh(store: store)
        await #expect(throws: DashboardError.self) { try await center.merge(confirmation, method: .squash, store: store) }
        #expect(merges == 0, "a reconnect needs a new confirmation")
        let fresh = try center.offer(need, store: store)
        #expect(try await center.merge(fresh, method: .squash, store: store))
        #expect(merges == 1)
    }

    @Test func rendersTheInboxAndItsCards() async throws {
        let (sample, store) = try await sample()
        defer { sample.leave() }
        let center = NeedsCenter.of(store)
        await center.refresh(store: store)
        let rows = center.rows(store: store)
        try RenderPreview.write("needs-inbox") {
            NeedsInboxView(store: store) { _ in }.frame(height: 760)
        }
        try RenderPreview.write("needs-cards") {
            VStack(spacing: 12) {
                ForEach(rows) { RequestCard(need: $0, store: store) }
                RequestSteps(index: 1, count: 4, previous: {}, next: {})
                HStack { ForEach(NeedPriority.allCases, id: \.self) { PriorityPill(priority: $0) } }
            }
        }
        try RenderPreview.write("thread-peek") {
            ThreadPeekView(store: store, key: ThreadKey(host: SampleComputer.hostId, thread: rows[0].threadId)) {}.frame(height: 560)
        }
    }
}
