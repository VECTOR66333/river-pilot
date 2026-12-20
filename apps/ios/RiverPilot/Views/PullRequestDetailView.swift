import RiverPilotKit
import SwiftUI

/// One pull request: what it is, each check, and what can be done with it
/// from here. A failed check opens its log; Merge asks its computer.
struct PullRequestDetailSheet: View {
    let model: AppModel
    /// The pull request as the row that opened this showed it: what is shown
    /// once it leaves the open ones.
    let opened: HostedPR

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var confirmation: HostedPR?
    @State private var copied = false
    @State private var log: String?

    private var hosted: HostedPR {
        model.dashboard.pullRequests(store: model.store).first { $0.id == opened.id } ?? opened
    }

    var body: some View {
        let hosted = hosted
        let pr = hosted.pr
        let merge = model.dashboard.merges[pr.url]
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(pr, merge: merge)
                    checks(hosted)
                    mergeControl(hosted, merge: merge)
                    actions(hosted)
                }
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Theme.Palette.page)
            .navigationTitle("Pull request")
            .onChange(of: merge) { _, now in
                if case .done(let reply) = now, reply.outcome == .merged { RatingPrompt.succeeded(host: hosted.hostId) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .tint(Theme.Palette.accent)
                        .accessibilityIdentifier("pr-detail-done")
                }
            }
            .navigationDestination(item: $log) { check in
                PullRequestCheckLogView(model: model, hosted: hosted, check: check)
            }
        }
        .sheet(item: $confirmation) { confirmed in
            PullRequestMergeSheet(model: model, hosted: confirmed)
                .presentationDetents([.medium, .large])
        }
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copied = false
        }
        .accessibilityIdentifier("pr-detail")
    }

    // MARK: - Parts

    private func header(_ pr: DashboardPR, merge: DashboardStore.MergeState?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text([pr.repository, pr.number.map { "#\($0)" }].compactMap { $0 }.joined(separator: " "))
                .font(Theme.Typeface.detail.monospacedDigit())
                .foregroundStyle(Theme.Palette.muted)
                .accessibilityIdentifier("pr-detail-number")
            Text(pr.title.isEmpty ? "Pull request" : pr.title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("pr-detail-title")
            FlowLayout {
                Pill(badge: Self.stateBadge(pr, merge: merge)).accessibilityIdentifier("pr-detail-state")
                ForEach(pr.badges.filter { $0.text != "Draft" }, id: \.self) { Pill(badge: $0) }
            }
            if !pr.threadTitle.isEmpty {
                Text(pr.threadTitle).font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 26)
    }

    /// The state the host last sent, or Merged once this phone's merge went through.
    static func stateBadge(_ pr: DashboardPR, merge: DashboardStore.MergeState?) -> PullRequestBadge {
        if case .done(let reply) = merge, reply.outcome == .merged { return .merged }
        return pr.stateBadge
    }

    @ViewBuilder
    private func checks(_ hosted: HostedPR) -> some View {
        let checks = hosted.pr.checkDetails ?? []
        let readable = model.dashboard.canReadLogs(for: hosted, store: model.store)
        SectionLabel(title: "Checks", detail: hosted.pr.checkUnavailable == true ? nil : hosted.pr.checkSummary)
        if hosted.pr.checkUnavailable == true {
            Text("Return to Pull requests and pull down to refresh.")
                .font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted)
                .padding(.bottom, 26)
        } else if checks.isEmpty {
            Text(Self.noChecksNote(hosted.pr))
                .font(Theme.Typeface.detail)
                .foregroundStyle(Theme.Palette.muted)
                .padding(.bottom, 26)
                .accessibilityIdentifier("pr-detail-no-checks")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(checks.enumerated()), id: \.offset) { index, check in
                    RowDivider(first: index == 0, inset: 40)
                    if check.result == .failed {
                        Button { log = check.name } label: { PullRequestCheckRow(check: check, opens: readable) }
                            .buttonStyle(PressedRowStyle())
                            .disabled(!readable)
                            .accessibilityIdentifier("pr-check-\(check.name)")
                    } else {
                        PullRequestCheckRow(check: check, opens: false)
                            .accessibilityIdentifier("pr-check-\(check.name)")
                    }
                }
            }
            .riverPilotCard()
            .padding(.bottom, readable || !checks.contains { $0.result == .failed } ? 26 : 8)
            if !readable, checks.contains(where: { $0.result == .failed }) {
                Text("A failed check's log can be read while its computer is online and up to date.")
                    .font(.footnote).foregroundStyle(Theme.Palette.muted)
                    .padding(.bottom, 26)
            }
        }
    }

    static func noChecksNote(_ pr: DashboardPR) -> String {
        switch pr.checks {
        case "passed", "passing": "Every check passed. Its computer did not list them by name."
        case "failed", "failing": "A check failed. Its computer did not list them by name; open the thread or GitHub to see which."
        case "pending": "Checks are running. Its computer did not list them by name."
        default: "No checks reported."
        }
    }

    @ViewBuilder
    private func mergeControl(_ hosted: HostedPR, merge: DashboardStore.MergeState?) -> some View {
        let obstacle = model.dashboard.mergeObstacle(for: hosted, store: model.store)
        VStack(alignment: .leading, spacing: 8) {
            if case .done(let reply) = merge {
                Label(reply.summary ?? reply.outcome.label, systemImage: "checkmark.circle.fill")
                    .font(Theme.Typeface.body.weight(.medium))
                    .foregroundStyle(Theme.Palette.success)
                    .accessibilityIdentifier("pr-merge-result")
            } else {
                Button { confirmation = hosted } label: {
                    HStack(spacing: 8) {
                        if merge == .merging { ProgressView().controlSize(.small).tint(Theme.Palette.page) }
                        Text(merge == .merging ? "Merging…" : "Merge…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(InkButtonStyle())
                .disabled(obstacle != nil || merge == .merging)
                .accessibilityIdentifier("pr-merge")
                if let obstacle {
                    Text(obstacle)
                        .font(.footnote).foregroundStyle(Theme.Palette.muted)
                        .accessibilityIdentifier("pr-merge-caption")
                } else if case .failed(let message) = merge {
                    Text(message)
                        .font(.footnote).foregroundStyle(Theme.Palette.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("pr-merge-error")
                }
            }
        }
        .padding(.bottom, 26)
    }

    private func actions(_ hosted: HostedPR) -> some View {
        let page = hosted.pr.gitHubURL
        return VStack(spacing: 0) {
            Button {
                dismiss()
                model.push(.thread(hosted.threadKey))
            } label: {
                PullRequestActionRow(title: "Open owning thread", icon: "bubble.left", chevron: true)
            }
            .buttonStyle(PressedRowStyle())
            .accessibilityIdentifier("pr-open-thread")
            RowDivider(first: false, inset: 44)
            Button {
                if let page { openURL(page) }
            } label: {
                PullRequestActionRow(title: "Open in browser", icon: "safari", dimmed: page == nil)
            }
            .buttonStyle(PressedRowStyle())
            .disabled(page == nil)
            .accessibilityIdentifier("pr-open-browser")
            RowDivider(first: false, inset: 44)
            Button {
                UIPasteboard.general.string = hosted.pr.url
                copied = true
            } label: {
                PullRequestActionRow(title: copied ? "Copied" : "Copy link", icon: copied ? "checkmark" : "link")
            }
            .buttonStyle(PressedRowStyle())
            .accessibilityIdentifier("pr-copy-link")
        }
        .riverPilotCard()
    }
}

/// A check: how it went, its name, and whether the branch needs it.
private struct PullRequestCheckRow: View {
    let check: PullRequestCheck
    /// Whether a tap reads its log.
    let opens: Bool

    var body: some View {
        HStack(spacing: 10) {
            mark.frame(width: 18)
            Text(check.name)
                .font(Theme.Typeface.rowTitle)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if check.required {
                Pill(badge: .required)
            }
            Spacer(minLength: 8)
            if opens {
                Text("Log").font(.footnote).foregroundStyle(Theme.Palette.muted)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(check.name), \(word)\(check.required ? ", required" : "")")
        .accessibilityHint(opens ? "Reads its log" : "")
    }

    @ViewBuilder
    private var mark: some View {
        switch check.result {
        case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.Palette.success)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.Palette.error)
        case .pending: StatusMark(mark: ThreadMark(status: .running, unread: false)).frame(width: 14, height: 14)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(Theme.Palette.subtle)
        }
    }

    private var word: String {
        switch check.result {
        case .passed: "passed"
        case .failed: "failed"
        case .pending: "pending"
        case .skipped: "skipped"
        }
    }
}

/// One thing to do with a pull request, as a row.
private struct PullRequestActionRow: View {
    let title: String
    let icon: String
    var chevron = false
    var dimmed = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(dimmed ? Theme.Palette.subtle : Theme.Palette.muted)
                .frame(width: 18)
            Text(title)
                .font(Theme.Typeface.rowTitle)
                .foregroundStyle(dimmed ? Theme.Palette.subtle : Color.primary)
            Spacer(minLength: 8)
            if chevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}

/// How to merge, and the one button that does it. The answer shows here: a
/// refusal stays under the button, and a merge closes the sheet.
struct PullRequestMergeSheet: View {
    let model: AppModel
    let hosted: HostedPR

    @Environment(\.dismiss) private var dismiss
    @AppStorage("pullRequestMergeMethod") private var stored = MergeMethod.squash.rawValue

    private var method: MergeMethod { MergeMethod(rawValue: stored) ?? .squash }

    var body: some View {
        let pr = hosted.pr
        let state = model.dashboard.merges[pr.url]
        let obstacle = model.dashboard.mergeObstacle(for: hosted, store: model.store)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(pr.title.isEmpty ? "Pull request" : pr.title)
                        .font(Theme.Typeface.body.weight(.semibold))
                        .lineLimit(2)
                    Text([pr.repository, pr.number.map { "#\($0)" }].compactMap { $0 }.joined(separator: " "))
                        .font(Theme.Typeface.detail.monospacedDigit())
                        .foregroundStyle(Theme.Palette.muted)
                        .padding(.top, 2)
                        .padding(.bottom, 18)
                    VStack(spacing: 0) {
                        ForEach(MergeMethod.allCases) { choice in
                            RowDivider(first: choice == MergeMethod.allCases.first, inset: 14)
                            Button {
                                stored = choice.rawValue
                                model.dashboard.clearMergeFailure(pr.url)
                            } label: {
                                methodRow(choice)
                            }
                            .buttonStyle(PressedRowStyle())
                            .disabled(state == .merging)
                            .accessibilityIdentifier("pr-merge-method-\(choice.rawValue)")
                            .accessibilityAddTraits(choice == method ? .isSelected : [])
                        }
                    }
                    .riverPilotCard()
                    .padding(.bottom, 18)

                    if case .failed(let message) = state {
                        Text(message)
                            .font(.footnote).foregroundStyle(Theme.Palette.error)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 12)
                            .accessibilityIdentifier("pr-merge-sheet-error")
                    } else if let obstacle, state != .merging {
                        Text(obstacle)
                            .font(.footnote).foregroundStyle(Theme.Palette.muted)
                            .padding(.bottom, 12)
                            .accessibilityIdentifier("pr-merge-sheet-caption")
                    }

                    Button {
                        model.dashboard.merge(hosted, method: method, store: model.store)
                    } label: {
                        HStack(spacing: 8) {
                            if state == .merging { ProgressView().controlSize(.small).tint(Theme.Palette.page) }
                            Text(state == .merging ? "Merging…" : method.confirmTitle)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(InkButtonStyle())
                    .disabled(state == .merging || obstacle != nil)
                    .accessibilityIdentifier("pr-merge-confirm")

                    Text("This merges on GitHub from \(model.dashboard.host(for: hosted, store: model.store)?.name ?? "its computer"). It cannot be undone here.")
                        .font(.footnote).foregroundStyle(Theme.Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                }
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .background(Theme.Palette.page)
            .navigationTitle("Merge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(state == .merging ? "Close" : "Cancel") { dismiss() }
                        .tint(Theme.Palette.accent)
                        .accessibilityIdentifier("pr-merge-cancel")
                }
            }
        }
        .onChange(of: state) { _, new in
            if case .done = new { dismiss() }
        }
        .onDisappear { model.dashboard.clearMergeFailure(pr.url) }
        .accessibilityIdentifier("pr-merge-sheet")
    }

    private func methodRow(_ choice: MergeMethod) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(choice.title).font(Theme.Typeface.rowTitle).foregroundStyle(.primary)
                Text(choice.detail).font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            Image(systemName: choice == method ? "checkmark.circle.fill" : "circle")
                .font(.body)
                .foregroundStyle(choice == method ? Theme.Palette.accent : Theme.Palette.subtle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}
