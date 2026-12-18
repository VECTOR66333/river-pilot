import RiverPilotKit
import SwiftUI

/// A thread as one row: its mark, title, a line, and a time or a chevron.
struct FleetRow: View {
    let thread: FleetThread
    let detail: String
    var time: Date?
    var chevron = false
    var twoLines = false
    var plain = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusMark(mark: ThreadMark(
                status: thread.thread.status, unread: thread.thread.unread,
                needsYou: thread.state == .needsYou, compacting: thread.thread.compacting == true))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(thread.thread.title.isEmpty ? "Untitled" : thread.thread.title)
                    .font(thread.thread.unread ? Theme.Typeface.rowTitleUnread : Theme.Typeface.rowTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !detail.isEmpty {
                    InlineText(detail)
                        .font(Theme.Typeface.detail)
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(twoLines ? 2 : 1)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 8)
            if let time {
                Text(Theme.shortTime(time)).font(.footnote).foregroundStyle(Theme.Palette.subtle).monospacedDigit()
            } else if chevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.Palette.subtle).padding(.top, 3)
            }
        }
        .padding(.horizontal, plain ? 2 : 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A recorded result as a row: the thread, the result's first sentences, the time.
struct ResultRow: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusMark(mark: ThreadMark(status: .idle, unread: false)).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.threadTitle.isEmpty ? "Untitled" : entry.threadTitle).font(Theme.Typeface.rowTitle).foregroundStyle(.primary).lineLimit(1)
                InlineText(entry.summary).font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted).lineLimit(2)
            }
            Spacer(minLength: 8)
            if let date = entry.date {
                Text(Theme.shortTime(date)).font(.footnote).foregroundStyle(Theme.Palette.subtle).monospacedDigit()
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The hairline between two rows, from under the title.
struct RowDivider: View {
    let first: Bool
    var inset: CGFloat = 40

    var body: some View {
        if !first {
            Rectangle().fill(Theme.Palette.border).frame(height: 0.5).padding(.leading, inset)
        }
    }
}

/// A row under a finger: a quiet pill inside its card.
struct PressedRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed { Theme.shape(12).fill(Theme.Palette.pressed).padding(4) }
            }
            .contentShape(Rectangle())
    }
}

/// A thread as one line: its mark and title, then its pull request, its
/// computer, how much waits on the user, and how long ago it was used. A
/// second line shows only for a move. Read, Unread and Stop are in the row's
/// menu; it has no swipes. A retired thread's row is its title alone.
struct ThreadRowButton: View {
    let model: AppModel
    let row: ThreadRow
    let depth: Int
    let showHost: Bool
    var moveError: String?
    var pullRequest: DashboardPR?
    var hostTint: Color?
    /// Set for a row at the list's foot, which names its warp itself.
    var backlogWarp: WarpSection?
    var isChief = false
    /// The phone is loading the row's computer: its glyph pulses.
    var syncing = false
    /// A row in the archive: nothing it could be doing.
    var retired = false
    /// A move this list sent itself, said under the title until it lands.
    var busyNote: String?
    /// Keeps the row lit for a moment after its conversation closes.
    var highlight: ReturnHighlight?
    @ScaledMetric(relativeTo: .callout) private var height: CGFloat = 41
    /// Where a thread's title starts in its card, past its mark.
    static let titleInset: CGFloat = 38
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let store = model.store
        let owner = store.host(row.hostId)
        let thread = owner?.thread(row.thread.id) ?? row.thread
        let items = (owner?.snapshot?.items ?? []).filter { $0.threadId == thread.id }
        let requests = items.filter(\.isPendingRequest)
        let alerts = owner?.snapshot?.alerts[thread.id] ?? 0
        let running = (owner?.snapshot?.threads ?? []).filter { $0.parent == thread.id && $0.status.isBusy }.count
        let activity = ThreadActivity(
            thread: thread, requests: requests, alerts: alerts, runningChildren: running,
            toolNames: ThreadActivity.toolNames(items))
        let note = store.moving.contains(row.key) ? "Moving…" : busyNote ?? moveError
        let state = FleetState(thread, needsYou: row.attention == .waiting)
        let waiting = requests.count + alerts
        Button {
            Haptics.rowTap()
            model.push(.thread(ThreadKey(host: row.hostId, thread: row.thread.id)))
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    StatusMark(mark: row.mark, spins: true)
                    HStack(spacing: 6) {
                        Text(thread.title.isEmpty ? "Untitled" : thread.title)
                            .font(thread.unread ? Theme.Typeface.threadRowUnread : Theme.Typeface.threadRow)
                            .foregroundStyle(retired ? AnyShapeStyle(Theme.Palette.muted) : AnyShapeStyle(.primary))
                            .opacity(row.hostOnline ? 1 : 0.6)
                            // One line, but at the accessibility sizes it would cut nearly every title short.
                            .lineLimit(textSize.isAccessibilitySize ? 3 : 1)
                            .multilineTextAlignment(.leading)
                        // The Chief of Staff's mark follows its name.
                        if isChief { DelegateMark() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) { trailing(thread, waiting: waiting) }
                }
                if let note {
                    Text(note).font(Theme.Typeface.detail)
                        .foregroundStyle(moveError == nil ? Theme.Palette.muted : Theme.Palette.error)
                        .multilineTextAlignment(.leading)
                        .padding(.leading, 24)
                        .padding(.bottom, 9)
                }
            }
            .padding(.leading, 14 + CGFloat(min(depth, 4)) * 18)
            .padding(.trailing, 14)
            .frame(minHeight: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedRowStyle())
        .background { if let highlight { ReturnHighlightPill(highlight: highlight, key: row.key) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(
            thread: thread, state: state, detail: note ?? activity.label, waiting: waiting))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("thread-\(row.thread.id)")
    }

    @ViewBuilder
    private func trailing(_ thread: RiverPilotThread, waiting: Int) -> some View {
        if let name = backlogWarp?.warpId == nil ? nil : backlogWarp?.title {
            Text(name)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(backlogWarp?.color.map(Theme.Palette.warp) ?? Theme.Palette.muted)
                .padding(.horizontal, 4)
                .background(Theme.Palette.warpFill(backlogWarp?.color), in: Theme.shape(4))
                .frame(maxWidth: 110, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
        }
        if let pullRequest {
            HStack(spacing: 2) {
                Image(systemName: "arrow.triangle.pull").font(.caption2.weight(.semibold))
                Circle().frame(width: 6, height: 6)
            }
            .foregroundStyle(pullRequest.stage.tint)
        }
        if showHost || !row.hostOnline {
            HostGlyph(name: row.hostName, online: row.hostOnline, tint: hostTint, syncing: syncing)
        }
        if waiting > 0 { NeedsBadge(count: waiting) }
        if let used = thread.lastUsed {
            Text(Theme.age(used)).font(Theme.Typeface.threadAge).foregroundStyle(Theme.Palette.muted).lineLimit(1).fixedSize()
        }
    }

    /// Everything the marks at the row's end draw, and what the thread is doing, in words.
    private func accessibilityLabel(thread: RiverPilotThread, state: FleetState, detail: String?, waiting: Int) -> String {
        let word: String? =
            switch thread.status {
            case .failed: "failed"
            case .disconnected: "disconnected"
            case .killed: "stopped"
            default:
                switch state {
                case .needsYou: "needs you"
                case .working: "working"
                case .finished: "unread"
                case .stopped, .quiet: nil
                }
            }
        return [
            thread.title.isEmpty ? "Untitled" : thread.title, word, detail, waiting > 1 ? "\(waiting) waiting" : nil,
            retired ? "retired" : nil,
            pullRequest.map { $0.number.map { "pull request \($0)" } ?? "pull request" },
            backlogWarp?.warpId == nil ? nil : backlogWarp?.title,
            showHost && !row.hostName.isEmpty ? row.hostName : nil, row.hostOnline ? nil : "computer offline",
            thread.lastUsed.map { Theme.age($0) },
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The row the user opened, lit while its conversation is up and for a
/// moment after they come back. Only each row's pill reads it, so lighting
/// one neither groups the list again nor draws any row again.
@Observable
final class ReturnHighlight {
    private(set) var key: ThreadKey?
    @ObservationIgnored private var fade: Task<Void, Never>?

    /// How long the row stays lit once the list is back, and how long it takes to fade.
    static let hold = Duration.milliseconds(300)
    static let fadeOut = 0.55

    func opened(_ key: ThreadKey) {
        fade?.cancel()
        self.key = key
    }

    func returned() {
        fade?.cancel()
        guard key != nil else { return }
        fade = Task {
            try? await Task.sleep(for: Self.hold)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: Self.fadeOut)) { key = nil }
        }
    }
}

/// The lit row's ground: the pill a pressed row shows.
private struct ReturnHighlightPill: View {
    let highlight: ReturnHighlight
    let key: ThreadKey

    var body: some View {
        if highlight.key == key {
            Theme.shape(12).fill(Theme.Palette.pressed).padding(4)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }
}

/// Tells the highlight which thread's page is on the Threads stack. A view of
/// its own, so a push or a pop does not build the list again.
struct ReturnHighlightWatcher: View {
    let model: AppModel
    let highlight: ReturnHighlight

    private var opened: ThreadKey? {
        if case .thread(let key)? = model.path(.threads).first { return key }
        return nil
    }

    var body: some View {
        Color.clear
            .onChange(of: opened) { _, opened in
                if let opened { highlight.opened(opened) } else { highlight.returned() }
            }
            .accessibilityHidden(true)
    }
}

/// What a long press on a thread's row offers. Its body runs when the menu
/// opens, not with every row the list draws.
struct ThreadRowMenu: View {
    let model: AppModel
    let row: ThreadRow
    /// The moves the thread may make now, each already checked against its computer.
    let edits: [PlacementEdit]
    var retired = false
    let peek: () -> Void
    let rename: (RiverPilotThread) -> Void
    let place: (PlacementEdit) -> Void
    /// Brings a retired thread back to Active, where its computer takes moves.
    var restore: (() -> Void)?

    var body: some View {
        let store = model.store
        let owner = store.host(row.hostId)
        let thread = owner?.thread(row.thread.id) ?? row.thread
        Section {
            Button("Peek latest", systemImage: "eye", action: peek)
                .accessibilityIdentifier("row-peek")
            if !retired {
                Button(thread.unread ? "Mark as read" : "Mark as unread", systemImage: thread.unread ? "checkmark.circle" : "circle.fill") {
                    Task { await store.act(host: row.hostId, .setUnread(threadId: thread.id, unread: !thread.unread)) }
                }
                .accessibilityIdentifier("row-unread")
            }
            if thread.isRunning {
                Button(row.hostOnline ? "Stop" : "Stop (computer offline)", systemImage: "stop.circle") {
                    Task { await store.act(host: row.hostId, .stop(threadId: thread.id)) }
                }
                .disabled(!row.hostOnline)
                .accessibilityIdentifier("row-stop")
            }
        }
        if !retired {
            let choice = ThreadNotify.of(row.key, in: model.defaults)
            Menu {
                Picker("Notifications", selection: Binding(get: { choice }, set: { notify($0) })) {
                    ForEach(ThreadNotify.allCases) { choice in
                        Label(choice.name, systemImage: choice.symbol).tag(choice)
                    }
                }
                .accessibilityIdentifier("row-notify")
            } label: {
                Label("Notifications", systemImage: choice.symbol)
            }
            .accessibilityIdentifier("row-notifications")
        }
        if owner?.snapshot?.capabilities?.titleEdits == true, row.hostOnline {
            Button("Rename…", systemImage: "pencil") { rename(thread) }
                .accessibilityIdentifier("row-rename")
        }
        Section {
            if let restore {
                Button("Move to Active", systemImage: "tray.and.arrow.up", action: restore)
                    .accessibilityIdentifier("row-restore")
            }
            if row.thread.parent == nil, edits.first?.from == row.thread.placement {
                ForEach(edits, id: \.to) { edit in
                    Button(edit.confirmation == nil ? edit.label : "\(edit.label)…", role: edit.to == .retired ? .destructive : nil) { place(edit) }
                        .accessibilityIdentifier("row-move-\(edit.to.rawValue)")
                }
            }
        }
    }

    private func notify(_ choice: ThreadNotify) {
        guard choice != ThreadNotify.of(row.key, in: model.defaults) else { return }
        ThreadNotify.set(choice, for: row.key, in: model.defaults)
        (UIApplication.shared.delegate as? AppDelegate)?.notifier.preferencesChanged()
    }
}
