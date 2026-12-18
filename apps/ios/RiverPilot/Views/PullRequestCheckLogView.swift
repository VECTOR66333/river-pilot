import RiverPilotKit
import SwiftUI

/// A failed check's log, asked of the pull request's computer when the page
/// opens. Find steps through the lines that hold what was typed.
struct PullRequestCheckLogView: View {
    let model: AppModel
    let hosted: HostedPR
    let check: String

    @State private var load = Load.loading
    @State private var attempt = 0
    @State private var query = ""
    @State private var matches: [Int] = []
    @State private var current = 0
    @State private var copied = false
    @FocusState private var finding: Bool

    private enum Load {
        case loading
        case failed(String)
        case loaded([String])
    }

    var body: some View {
        Group {
            switch load {
            case .loading:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Reading the log…").font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("pr-log-loading")
            case .failed(let message):
                VStack(spacing: 14) {
                    Text("The log could not be read").font(Theme.Typeface.body.weight(.semibold))
                    Text(message)
                        .font(Theme.Typeface.detail)
                        .foregroundStyle(Theme.Palette.error)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("pr-log-error")
                    Button("Try again") { attempt += 1 }
                        .buttonStyle(OutlineButtonStyle())
                        .accessibilityIdentifier("pr-log-retry")
                }
                .padding(.horizontal, 28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let lines):
                if lines.isEmpty {
                    Text("This check wrote no log.")
                        .font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("pr-log-empty")
                } else {
                    log(lines)
                }
            }
        }
        .background(Theme.Palette.page)
        .navigationTitle(check)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(copied ? "Copied" : "Copy log", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    guard case .loaded(let lines) = load else { return }
                    UIPasteboard.general.string = lines.joined(separator: "\n")
                    copied = true
                }
                .tint(Theme.Palette.accent)
                .disabled(!loaded)
                .accessibilityIdentifier("pr-log-copy")
            }
        }
        .task(id: attempt) { await read() }
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copied = false
        }
    }

    private var loaded: Bool {
        if case .loaded(let lines) = load { return !lines.isEmpty }
        return false
    }

    private func read() async {
        load = .loading
        do {
            let text = try await model.dashboard.checkLog(for: hosted, check: check, store: model.store)
            let lines = await Task.detached { PullRequestCheckLog.lines(text) }.value
            guard !Task.isCancelled else { return }
            load = .loaded(lines)
            find(in: lines)
        } catch {
            guard !Task.isCancelled else { return }
            load = .failed(DashboardStore.message(error))
        }
    }

    private func find(in lines: [String]) {
        matches = PullRequestCheckLog.matches(query, in: lines)
        current = 0
    }

    private func log(_ lines: [String]) -> some View {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = Set(matches)
        let focus = matches.indices.contains(current) ? matches[current] : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        PullRequestLogLine(text: lines[index], query: found.contains(index) ? typed : nil, current: index == focus)
                            .id(index)
                    }
                }
                .padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .top, spacing: 0) { findBar(lines) }
            .onChange(of: query) { _, _ in
                find(in: lines)
                if let first = matches.first { proxy.scrollTo(first, anchor: .center) }
            }
            .onChange(of: current) { _, new in
                guard matches.indices.contains(new) else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(matches[new], anchor: .center) }
            }
        }
        .accessibilityIdentifier("pr-log")
    }

    private func findBar(_ lines: [String]) -> some View {
        let typed = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(Theme.Palette.muted)
                TextField("Find in log", text: $query)
                    .font(Theme.Typeface.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($finding)
                    .onSubmit { step(1) }
                    .accessibilityIdentifier("pr-log-find")
                if typed {
                    Text(matches.isEmpty ? "No matches" : "\(current + 1) of \(matches.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityIdentifier("pr-log-find-count")
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.Palette.subtle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                    .accessibilityIdentifier("pr-log-find-clear")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Theme.Palette.surface, in: Theme.shape(Theme.Radius.block))
            stepper("chevron.up", "Previous match", "pr-log-find-previous") { step(-1) }
            stepper("chevron.down", "Next match", "pr-log-find-next") { step(1) }
        }
        .padding(.horizontal, Theme.Metrics.reading)
        .padding(.vertical, 8)
        .background(Theme.Palette.page)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.Palette.border).frame(height: 0.5) }
    }

    private func stepper(_ icon: String, _ label: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(matches.isEmpty ? Theme.Palette.subtle : Theme.Palette.accent)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(matches.isEmpty)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func step(_ delta: Int) {
        current = PullRequestCheckLog.step(current, by: delta, count: matches.count)
    }
}

/// One line of a log, with what was found marked in it.
private struct PullRequestLogLine: View {
    let text: String
    /// What to mark, when this line holds it.
    let query: String?
    /// Whether the stepper is on this line.
    let current: Bool

    var body: some View {
        Group {
            if let query {
                Text(marked(query))
            } else {
                Text(text.isEmpty ? " " : text)
            }
        }
        .font(Theme.Typeface.codeSmall)
        .foregroundStyle(.primary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Metrics.reading)
        .padding(.vertical, 1.5)
        .background(current ? Theme.Palette.warning.opacity(0.16) : Color.clear)
    }

    private func marked(_ query: String) -> AttributedString {
        var marked = AttributedString(text)
        FindMark.mark(query, in: &marked, with: Theme.Palette.warning.opacity(current ? 0.55 : 0.35))
        return marked
    }
}
