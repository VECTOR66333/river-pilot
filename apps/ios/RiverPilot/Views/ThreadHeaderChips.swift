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
    let pullRequests: [HostedPR]
    let model: AppModel
    let openPlan: () -> Void
    let openPullRequest: (HostedPR) -> Void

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
            if let first = pullRequests.first {
                let badge = ThreadPRBadge.hosted(pullRequests, model: model)
                AtDeadline(date: badge.freshUntil) { stale in
                    Group {
                        if pullRequests.count == 1 {
                            Button { openPullRequest(first) } label: {
                                chip {
                                    badge.icon(stale: stale)
                                    Text(verbatim: first.pr.number.map { "#\($0)" } ?? "PR")
                                        .font(.footnote.weight(.semibold).monospacedDigit())
                                }
                            }
                        } else {
                            Menu {
                                ForEach(pullRequests) { hosted in
                                    Button { openPullRequest(hosted) } label: {
                                        Text(verbatim: "\(hosted.pr.number.map { "#\($0) " } ?? "")\(hosted.pr.title)")
                                    }
                                }
                            } label: { chip { badge.icon(stale: stale) } }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(badge.label(stale: stale))
                    .accessibilityIdentifier("thread-pr")
                }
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
}

/// Only checks colour the dot. Review decisions and merge state have their own pills.
struct ThreadPRBadge {
    let prs: [DashboardPR]
    let live: Bool

    /// A different computer may have supplied the newest copy of a check.
    static func hosted(_ rows: [HostedPR], model: AppModel) -> Self {
        let live = rows.allSatisfy { row in
            model.dashboard.errors[row.hostId] == nil && model.store.hasCurrentSnapshot(row.hostId)
                && model.store.hasCurrentSnapshot(row.threadKey.host)
        }
        return Self(prs: rows.map(\.pr), live: live)
    }

    enum Checks: Int {
        case unknown, pending, passed, failed

        init(_ pr: DashboardPR) {
            self = switch pr.isDraft == true ? nil : pr.checksResult {
            case "failed": .failed
            case "passed": .passed
            case "pending": .pending
            default: .unknown
            }
        }

        var color: Color {
            switch self {
            case .unknown: Theme.Palette.subtle
            case .pending: Theme.Palette.warning
            case .passed: Theme.Palette.success
            case .failed: Theme.Palette.error
            }
        }
    }

    var checks: Checks { prs.map(Checks.init).max { $0.rawValue < $1.rawValue } ?? .unknown }

    var freshUntil: Date {
        guard live, !prs.contains(where: { $0.checkUnavailable == true }) else { return .distantPast }
        let oldest = prs.map { ISODate.parse($0.lastCheckedAt) ?? .distantPast }.min() ?? .distantPast
        return oldest.addingTimeInterval(120)
    }

    func label(stale: Bool) -> String {
        let names = prs.map { pr in
            ([pr.number.map { "Pull request \($0)" } ?? "Pull request"] + pr.badges.map(\.text)).joined(separator: ", ")
        }
        return names.joined(separator: "; ") + (stale ? ", status may be out of date" : "")
    }

    func icon(stale: Bool) -> some View {
        HStack(spacing: 2) {
            Image(.threadGitHub).resizable().frame(width: 13, height: 13)
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(checks.color).opacity(stale ? 0.45 : 1)
                        .padding(1.5).background(Theme.Palette.card, in: Circle())
                        .frame(width: 8, height: 8).offset(x: 2, y: 2)
                }
            if prs.count > 1 { Text(prs.count > 99 ? "99+" : "\(prs.count)").font(.caption2.monospacedDigit()) }
        }
        .fixedSize()
    }
}
