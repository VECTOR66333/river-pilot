import RiverPilotKit
import SwiftUI

/// The plan a thread is working through, as its chip and its strip show it.
nonisolated struct ActivePlan: Equatable, Sendable {
    let id: String
    var title: String
    var done: Int
    var total: Int
    /// The step being worked on, once the plan has been read.
    var step: String?

    var progress: String { "\(done)/\(total)" }

    /// The thread's newest plan that is not finished and has steps.
    static func of(thread: String, among plans: [PlanSummary]) -> ActivePlan? {
        plans.filter { plan in
            plan.threadId == thread && plan.state != "completed" && plan.state != "done" && (plan.tasks?.total ?? 0) > 0
        }
        .max { ($0.at ?? "") < ($1.at ?? "") }
        .map { ActivePlan(id: $0.id, title: $0.title, done: $0.tasks?.done ?? 0, total: $0.tasks?.total ?? 0) }
    }

    /// The same plan as its page reads: its steps counted, and the one in hand named.
    func read(_ detail: PlanDetail) -> ActivePlan? {
        guard detail.state != "completed", detail.state != "done" else { return nil }
        guard let todos = detail.todos, !todos.isEmpty else { return self }
        var plan = self
        if let title = detail.title, !title.isEmpty { plan.title = title }
        plan.total = todos.count
        plan.done = todos.filter { $0.status == "completed" || $0.status == "done" }.count
        let current = todos.first { $0.status == "in_progress" } ?? todos.first { $0.status != "completed" && $0.status != "done" }
        plan.step = current?.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return plan
    }
}

/// Floating over the top of the transcript: the thread's plan as "2/5" and its pull request as "#123" with how its checks stand.
struct ThreadChips: View {
    let plan: ActivePlan?
    let pullRequest: DashboardPR?
    let openPlan: () -> Void
    let openPullRequest: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let plan {
                Button(action: openPlan) {
                    chip {
                        Image(systemName: "checklist").font(.caption.weight(.semibold)).foregroundStyle(Theme.Palette.muted)
                        Text(verbatim: plan.progress).font(.footnote.weight(.semibold).monospacedDigit())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Plan, \(plan.done) of \(plan.total) steps done")
                .accessibilityHint("Opens the plan")
                .accessibilityIdentifier("thread-plan-chip")
            }
            if let pullRequest {
                Button(action: openPullRequest) {
                    chip {
                        Image(systemName: "arrow.triangle.pull").font(.caption.weight(.semibold)).foregroundStyle(pullRequest.stage.tint)
                        Text(verbatim: pullRequest.number.map { "#\($0)" } ?? "PR").font(.footnote.weight(.semibold).monospacedDigit())
                        Circle().fill(Self.checkColor(pullRequest)).frame(width: 7, height: 7)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    ([pullRequest.number.map { "Pull request \($0)" } ?? "Pull request"] + pullRequest.badges.map(\.text))
                        .joined(separator: ", ")
                )
                .accessibilityHint("Opens the pull request")
                .accessibilityIdentifier("thread-pr")
            }
            Spacer(minLength: 0)
        }
    }

    private func chip(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 5, content: content)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Theme.Palette.panel, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
            .frame(minHeight: 36)
            .contentShape(Rectangle())
    }

    /// The checks' state as a dot: the worst of what the pull request's pills say.
    static func checkColor(_ pr: DashboardPR) -> Color {
        let tones = pr.badges.map(\.tone)
        if tones.contains(.bad) { return Theme.Palette.error }
        if tones.contains(.running) { return Theme.Palette.warning }
        if tones.contains(.good) { return Theme.Palette.success }
        return Theme.Palette.subtle
    }
}
