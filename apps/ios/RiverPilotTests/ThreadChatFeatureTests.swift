import Foundation
import RiverPilotKit
import Testing

@testable import RiverPilot

@MainActor
struct ThreadChatFeatureTests {
    private func plan(_ id: String, thread: String?, state: String? = "active", done: Int, total: Int, at: String) -> PlanSummary {
        PlanSummary(id: id, title: "Plan \(id)", state: state, threadId: thread, tasks: DocProgress(done: done, total: total), at: at)
    }

    @Test func theActivePlanIsTheThreadsNewestUnfinishedOne() {
        let plans = [
            plan("old", thread: "t", done: 1, total: 4, at: "2026-01-01T00:00:00Z"),
            plan("new", thread: "t", done: 2, total: 5, at: "2026-02-01T00:00:00Z"),
            plan("done", thread: "t", state: "completed", done: 3, total: 3, at: "2026-03-01T00:00:00Z"),
            plan("other", thread: "u", done: 0, total: 2, at: "2026-04-01T00:00:00Z"),
            plan("empty", thread: "t", done: 0, total: 0, at: "2026-05-01T00:00:00Z"),
        ]
        let active = ActivePlan.of(thread: "t", among: plans)
        #expect(active?.id == "new")
        #expect(active?.progress == "2/5")
        #expect(ActivePlan.of(thread: "none", among: plans) == nil)
    }

    @Test func readingThePlanNamesTheStepInHand() {
        let listed = ActivePlan(id: "p", title: "Plan", done: 0, total: 3)
        let detail = PlanDetail(
            id: "p", title: "Ship it", state: "active",
            todos: [
                PlanTask(id: "1", content: "Write", status: "completed"),
                PlanTask(id: "2", content: " Test ", status: "in_progress"),
                PlanTask(id: "3", content: "Release", status: "pending"),
            ])
        let read = listed.read(detail)
        #expect(read == ActivePlan(id: "p", title: "Ship it", done: 1, total: 3, step: "Test"))
        #expect(listed.read(PlanDetail(id: "p", state: "completed")) == nil)
    }

    @Test func thePullRequestsDotShowsTheWorstOfItsChecks() throws {
        func pr(checks: String?, review: String? = nil) throws -> DashboardPR {
            let value: JSONValue = [
                "id": "1", "url": "https://example.test/pr/1", "number": 1, "threadId": "t", "threadTitle": "T", "title": "PR",
                "state": "OPEN", "checks": checks.map(JSONValue.string) ?? .null,
                "reviewDecision": review.map(JSONValue.string) ?? .null, "autoMerge": false,
            ]
            return try value.decode()
        }
        #expect(ThreadChips.checkColor(try pr(checks: "failed", review: "APPROVED")) == Theme.Palette.error)
        #expect(ThreadChips.checkColor(try pr(checks: "pending")) == Theme.Palette.warning)
        #expect(ThreadChips.checkColor(try pr(checks: "passed")) == Theme.Palette.success)
        #expect(ThreadChips.checkColor(try pr(checks: nil)) == Theme.Palette.subtle)
    }
}
