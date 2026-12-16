import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

@MainActor
struct UsabilityRenderTests {
    private let model = AppModel(
        keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
        removals: InMemoryPendingRemovalStore())

    @Test func rendersSyncStates() throws {
        try RenderPreview.write("sync-states") {
            VStack(alignment: .leading, spacing: 16) {
                ThreadTitle(
                    thread: RiverPilotThread(id: "a", title: "Refund rounding bug", lastUsedAt: Date().ISO8601Format(), status: .idle),
                    state: .quiet, project: "Payments")
                ThreadTitle(
                    thread: RiverPilotThread(id: "b", title: "Profile cold start", lastUsedAt: Date().ISO8601Format(), status: .running, runningTools: ["bash"]),
                    state: .working, project: "Infra", syncLabel: "Syncing…")
                ThreadTitle(
                    thread: RiverPilotThread(id: "c", title: "Reconcile ledger exports", lastUsedAt: Date().ISO8601Format(), status: .idle),
                    state: .quiet, project: nil, syncLabel: "Resyncing…")
                ThreadTitle(
                    thread: RiverPilotThread(id: "d", title: "Deploy canary", lastUsedAt: Date().ISO8601Format(), status: .failed),
                    state: .stopped, project: "Release", syncLabel: "Sync error")
            }
            .padding()
        }
    }

    @Test func rendersSyncBanner() throws {
        try RenderPreview.write("sync-banner") {
            SyncBanner(store: model.store, host: nil)
        }
    }

    @Test func rendersDocsView() throws {
        func ago(_ hours: Double) -> String { Date(timeIntervalSinceNow: -hours * 3600).ISO8601Format() }
        func steps(_ done: Int, _ all: [String]) -> [PlanTask] {
            all.enumerated().map { at, step in
                PlanTask(id: "\(at)", content: step, status: at < done ? "completed" : at == done ? "in_progress" : "pending")
            }
        }
        let plans = [
            PlanSummary(id: "1", title: "Fix the loss spike at step 41k", state: "active", threadTitle: "Fix loss spike", tasks: .init(done: 2, total: 5), at: ago(0.2)),
            PlanSummary(id: "2", title: "Launch the 8B run", state: "active", threadTitle: "Launch 8B run", tasks: .init(done: 1, total: 4), at: ago(0.9)),
            PlanSummary(id: "3", title: "Nightly eval sweep", state: "completed", threadTitle: "Eval sweep", tasks: .init(done: 4, total: 4), at: ago(50)),
            PlanSummary(id: "4", title: "Move checkpoints to cold storage", state: "active", threadTitle: "Storage cleanup", at: ago(200)),
            PlanSummary(id: "5", title: "Still being read", state: "active", threadTitle: "Data mix", tasks: .init(done: 0, total: 3), at: ago(300)),
        ]
        let briefs = [
            BriefSummary(id: "6", title: "Why the loss spiked", threadTitle: "Fix loss spike", at: ago(0.1)),
            BriefSummary(id: "7", title: "8B run: first day", threadTitle: "Launch 8B run", at: ago(0.5)),
            BriefSummary(id: "8", title: "Evals, week 50", threadTitle: "Eval sweep", at: ago(50)),
        ]
        let previews = [
            "1": DocPreview(title: "", steps: steps(2, ["Reproduce from the 40k checkpoint", "Compare gradient norms by layer", "Lower the warmup for the router", "Rerun 2k steps and compare", "Write up the cause"]), text: nil),
            "2": DocPreview(title: "", steps: steps(1, ["Freeze the data mix", "Reserve 64 nodes", "Smoke test for 200 steps", "Start and watch the first hour"]), text: nil),
            "3": DocPreview(title: "", steps: steps(4, ["List the checkpoints", "Run the six suites", "Chart against last week", "Post the summary"]), text: nil),
            "4": DocPreview(title: "", text: "Runs older than 60 days keep only their **best** checkpoint.\n\n## Order\n\n1. Copy to cold storage\n2. Verify the checksums\n3. Delete the originals\n\nNothing is deleted before its copy verifies, and the list is posted for a day first."),
            "6": DocPreview(title: "Why the loss spiked", text: "# Why the loss spiked\n\nThe spike starts at step 41,200, when one data shard repeats.\n\n## What we saw\n\n- Gradient norms in the router rise first\n- Every other layer follows within 50 steps\n\nSkipping the shard removes the spike, with no change to the rest of the run."),
            "7": DocPreview(title: "", text: "Throughput held at 92% of target.\n\nTwo nodes were replaced, with no lost steps.\n\nValidation loss is ahead of the 3B run at the same step."),
            "8": DocPreview(title: "", text: "| Suite | Change |\n|---|---|\n| Math | +2.1 |\n| Code | 0.0 |\n| Long context | -0.8 |\n\nThe drop comes from one suite with a changed prompt."),
        ]
        for (segment, name) in [(DocSegment.plans, "docs-plans"), (.briefs, "docs-briefs")] {
            try RenderPreview.write(name) {
                DocsView(model: model, preloadedPlans: plans, preloadedBriefs: briefs, preloadedPreviews: previews, segment: segment)
                    .frame(height: 760)
            }
        }
    }

    /// The list as the daemon sends it (`plan_summary`): no text, steps as counts, and what is in the trash.
    @Test func docsListsWhatTheComputerSends() throws {
        let sent = Data("""
            {"plans": [
                {"id": "a", "kind": "plan", "title": "Kept", "state": "active", "threadId": "t", "revision": 3,
                 "tasks": {"done": 2, "total": 5}, "at": "2026-12-15T20:00:00.123Z"},
                {"id": "b", "kind": "plan", "title": "Thrown away", "trashed": true}
            ], "briefs": [
                {"id": "c", "kind": "brief", "title": "Brief", "threadId": "t", "revision": 1, "at": "2026-12-15T20:00:00Z"},
                {"id": "d", "kind": "brief", "title": "Thrown away", "trashed": true}
            ]}
            """.utf8)
        let value = try JSONDecoder().decode(JSONValue.self, from: sent)
        let plans = decodePlans(value)
        #expect(plans.map(\.id) == ["a"])
        #expect(plans.first?.tasks == DocProgress(done: 2, total: 5))
        #expect(ISODate.parse(plans.first?.at) != nil)
        #expect(decodeBriefs(value).map(\.id) == ["c"])
        // A changed document is read again.
        var changed = plans[0]
        changed.revision = 4
        #expect(DocCard(changed).version != DocCard(plans[0]).version)
    }

    @Test func aPreviewIsTheStartOfItsDocument() {
        let steps = [
            PlanTask(id: "1", content: "Dropped", status: "cancelled"), PlanTask(id: "2", content: "Kept", status: "pending"),
        ]
        #expect(DocPreview(title: "T", steps: steps, text: "Text").steps.map(\.content) == ["Kept"])
        #expect(DocPreview(title: "T", steps: steps, text: "Text").lines.isEmpty)
        // Its title is the card's already, and markup is not words.
        let brief = DocPreview(title: "T", steps: [], text: "# T\n\nA **bold** [link](https://example.com)\n\n- one\n- two")
        #expect(brief.lines.map(\.text) == ["A bold link", "• one", "• two"])
        #expect(DocPreview(title: "T", text: nil).lines.isEmpty)
        // A long document is not laid out past its card.
        #expect(DocPreview(title: "T", text: String(repeating: "Line\n\n", count: 5000)).lines.count == 8)
    }

    @Test func rendersDocsBeforeThereAreAny() throws {
        for (segment, name) in [(DocSegment.plans, "docs-no-plans"), (.briefs, "docs-no-briefs")] {
            try RenderPreview.write(name) {
                DocsView(model: model, preloadedPlans: [], preloadedBriefs: [], segment: segment)
                    .frame(height: 660)
            }
        }
    }

    @Test func rendersPlanDetail() throws {
        let detail = PlanDetail(
            id: "1",
            title: "Migrate payment ledger",
            summary: "Move the ledger from Postgres to the new event store, keeping sub-cent precision.",
            text: "The migration copies rows in batches of 1000, verifying checksums after each batch.",
            state: "active",
            threadTitle: "Reconcile ledger exports",
            todos: [
                PlanTask(id: "1", content: "Add migration script", status: "completed"),
                PlanTask(id: "2", content: "Run on staging", status: "in_progress"),
                PlanTask(id: "3", content: "Deploy to production", status: "pending"),
                PlanTask(id: "4", content: "Old approach (dropped)", status: "cancelled"),
            ])
        try RenderPreview.write("docs-plan-detail") {
            PlanDetailView(model: model, hostId: "h", planId: "p", preloaded: detail)
                .frame(height: 600)
        }
    }

    @Test func rendersBriefDetail() throws {
        let detail = BriefDetail(
            id: "3",
            title: "Weekly infrastructure review",
            summary: "Three nodes replaced, canary passed.",
            text: """
            ## Summary

            Replaced three degraded nodes in region-west. The release canary ran for 45 minutes \
            with zero errors. GPU utilization is back to 94%.
            """)
        try RenderPreview.write("docs-brief-detail") {
            BriefDetailView(model: model, hostId: "h", briefId: "b", preloaded: detail)
                .frame(height: 400)
        }
    }
}
