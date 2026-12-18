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
    func call(host: String, _ name: String, args: JSONValue) async throws -> JSONValue { throw CancellationError() }
}

/// The Needs-you inbox against the sample computer, through the app's own store.
@MainActor
struct NeedsInboxTests {
    /// The sample's need to do by hand, as the kit's `SampleContent.budgetNeed` names it.
    private let budgetNeed = "need-eval-budget"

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
        try await center.merge(pull, method: .squash, store: store)
        #expect(!center.rows(store: store).contains { $0.id == pull.id })
        #expect(await eventually { center.needs[SampleComputer.hostId]?.contains { $0.pr != nil } == false })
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
