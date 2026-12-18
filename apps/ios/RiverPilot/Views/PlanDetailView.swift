import RiverPilotKit
import SwiftUI

/// A plan: how far along it is, its steps and its text, and, while it waits
/// to be built, the button that starts its thread on it.
struct PlanDetailView: View {
    let model: AppModel
    let hostId: String
    let planId: String
    var preloaded: PlanDetail?

    @State private var error: String?
    /// The build is on its way to the computer.
    @State private var building = false
    /// The revision the computer took for building, until the plan read again says so itself.
    @State private var built: Double?
    @State private var buildError: String?
    @State private var confirming = false

    private var store: ThreadStore { model.store }
    private var ref: DocRef { DocRef(host: hostId, id: planId) }
    /// What was read before shows at once, and is read again behind it.
    private var detail: PlanDetail? { preloaded ?? model.documents.planDetail(ref) }

    var body: some View {
        let detail = detail
        ScrollView {
            if let detail {
                planContent(detail)
            } else if let error {
                Text(error).foregroundStyle(Theme.Palette.error).font(.footnote).padding()
            } else {
                ProgressView().padding(.top, 60)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.Palette.page)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let detail { buildBar(detail) }
        }
        .navigationTitle(detail?.title ?? "Plan")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: ref) { await load() }
        .alert("Build plan", isPresented: $confirming) {
            Button("Start build") { if let detail { build(detail) } }
                .accessibilityIdentifier("plan-build-confirm")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("plan-build-cancel")
        } message: {
            Text(confirmation(detail))
        }
    }

    private var host: HostState? { store.host(hostId) }

    private func stage(_ plan: PlanDetail) -> String {
        let running = plan.threadId.flatMap { host?.thread($0) }?.status == .running
        return PlanBuild.stage(
            state: plan.state, revision: plan.revision, builtRevision: plan.builtRevision, threadRunning: running,
            justBuilt: building || (built != nil && built == plan.revision && plan.builtRevision != plan.revision))
    }

    private func availability(_ plan: PlanDetail) -> PlanBuild.Availability {
        // While the build is on its way the button stays, spinning, so it is seen to be taken.
        let stage = building ? "active" : stage(plan)
        let online = host?.online == true && store.connectionState(for: hostId) == .open
        return PlanBuild.availability(stage: stage, online: online, capable: host?.snapshot?.capabilities?.buildPlan == true)
    }

    private func confirmation(_ plan: PlanDetail?) -> String {
        let name = plan?.title.map { "“\($0)”" } ?? "this plan"
        let revision = plan?.revision.map { " (revision \(Int($0)))" } ?? ""
        let computer = host.map { " on \($0.name)" } ?? ""
        return "Start building \(name)\(revision)\(computer)?"
    }

    @ViewBuilder
    private func planContent(_ plan: PlanDetail) -> some View {
        let stage = stage(plan)
        VStack(alignment: .leading, spacing: 16) {
            if let title = plan.title {
                Text(title).font(.title2.weight(.bold))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(PlanBuild.label(stage))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        stage == "completed" || stage == "done" ? Theme.Palette.success.opacity(0.15) : Color.primary.opacity(0.07), in: Capsule())
                    .accessibilityIdentifier("plan-stage")
                if let meta = meta(plan) {
                    Text(meta)
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.muted)
                        .accessibilityIdentifier("plan-meta")
                }
                if let thread = plan.threadId, !thread.isEmpty {
                    OwnerThreadLink(title: plan.threadTitle) { model.push(.thread(ThreadKey(host: hostId, thread: thread))) }
                } else if let title = plan.threadTitle {
                    OwnerThreadLink(title: title, action: nil)
                }
            }
            if let summary = plan.summary, !summary.isEmpty {
                MarkdownView(text: summary)
            }
            if let todos = plan.todos, !todos.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Tasks").font(.headline)
                    ForEach(todos) { task in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: DocStep.symbol(task.status))
                                .font(.footnote)
                                .foregroundStyle(DocStep.color(task.status))
                                .frame(width: 16)
                            Text(task.content)
                                .font(.subheadline)
                                .strikethrough(task.status == "cancelled")
                                .foregroundStyle(task.status == "cancelled" ? .secondary : .primary)
                        }
                    }
                }
            }
            if let text = plan.text, !text.isEmpty {
                Divider()
                MarkdownView(text: text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }

    /// The revision, the computer, and when the plan last changed.
    private func meta(_ plan: PlanDetail) -> String? {
        let parts = [
            plan.revision.map { "Revision \(Int($0))" }, host?.name,
            ISODate.parse(plan.at).map { "Updated \(Theme.shortTime($0))" },
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func buildBar(_ plan: PlanDetail) -> some View {
        let availability = availability(plan)
        if availability != .hidden || buildError != nil {
            VStack(spacing: 8) {
                if availability != .hidden {
                    Button {
                        buildError = nil
                        confirming = true
                    } label: {
                        HStack(spacing: 8) {
                            if building { ProgressView().tint(Theme.Palette.card) }
                            Text(building ? "Starting…" : "Build plan")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(InkButtonStyle())
                    .disabled(availability != .ready)
                    .allowsHitTesting(!building)
                    .accessibilityIdentifier("plan-build")
                }
                if case .unavailable(let why) = availability {
                    Text(why)
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.muted)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("plan-build-caption")
                }
                if let buildError {
                    Text(buildError)
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.error)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("plan-build-error")
                }
            }
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(Theme.Palette.page)
            .overlay(alignment: .top) { Divider() }
        }
    }

    /// Asks the computer to build this revision. The button shows it at once;
    /// a refusal is said under it, and the plan can be built again.
    private func build(_ plan: PlanDetail) {
        guard !building, preloaded == nil else { return }
        building = true
        buildError = nil
        let revision = plan.revision
        Task {
            do {
                let reply = try await store.call(
                    host: hostId, "build_plan", args: PlanBuild.arguments(id: planId, revision: revision, threadId: plan.threadId))
                built = reply["builtRevision"]?.numberValue ?? revision
                building = false
                // The plan as its computer has it now, behind what shows.
                _ = try? await model.documents.readPlan(ref, store: store)
            } catch {
                building = false
                buildError = "Could not build this plan: \(error.localizedDescription)"
            }
        }
    }

    private func load() async {
        guard preloaded == nil else { return }
        do {
            try await model.documents.readPlan(ref, store: store)
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            // A plan that already shows stays, rather than an error in its place.
            self.error = "Could not load plan: \(error.localizedDescription)"
        }
    }
}

/// The thread a plan or brief came from: a link that opens it.
struct OwnerThreadLink: View {
    var title: String?
    var action: (() -> Void)?

    var body: some View {
        Button {
            action?()
        } label: {
            HStack(spacing: 5) {
                Text("Owner thread").foregroundStyle(Theme.Palette.muted)
                if let title, !title.isEmpty {
                    Text(title).lineLimit(1).foregroundStyle(.primary)
                }
                if action != nil {
                    Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.muted)
                }
            }
            .font(.footnote.weight(.medium))
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .accessibilityIdentifier("owner-thread")
        .accessibilityLabel("Owner thread\(title.map { ", \($0)" } ?? "")")
    }
}
