import RiverPilotKit
import SwiftUI

/// Everything that waits on the user, from every thread on every paired
/// computer, in one sheet: questions, approvals, pull requests and things to
/// do by hand, the most pressing first. A row opens its request alone, to
/// answer it there and move on to the next.
///
/// Present it as a sheet. `open` shows a thread; the sheet closes itself
/// first. `showing` is the thread on the page under the sheet, if any.
struct NeedsInboxView: View {
    let store: ThreadStore
    var showing: ThreadKey?
    let open: (ThreadKey) -> Void
    @State private var filter = NeedFilter.all
    /// The request shown alone; nil shows the list.
    @State private var focus: String?
    @State private var peek: PeekTarget?
    @Environment(\.dismiss) private var dismiss

    init(store: ThreadStore, showing: ThreadKey? = nil, open: @escaping (ThreadKey) -> Void) {
        self.store = store
        self.showing = showing
        self.open = open
    }

    /// How many requests are open, for the badge on the inbox's button. It
    /// reads what the store and the inbox already hold: no transcript, no
    /// call, nothing sorted. Put `.tracksNeeds(store)` on the view that
    /// shows the badge to count pull requests and actions while the inbox
    /// is closed; without it, it counts the open questions and approvals.
    static func needsCount(store: ThreadStore) -> Int {
        NeedsCenter.of(store).count(store: store)
    }

    private var center: NeedsCenter { NeedsCenter.of(store) }

    var body: some View {
        let all = center.rows(store: store)
        let rows = NeedsInbox.filtered(all, by: filter)
        let ids = rows.map(\.id)
        NavigationStack {
            Group {
                if let focused = rows.first(where: { $0.id == focus }) {
                    NeedFocus(
                        need: focused, index: ids.firstIndex(of: focused.id) ?? 0, count: rows.count, store: store,
                        keepsTranscript: focused.threadKey == showing,
                        step: { offset in
                            if let next = NeedsInbox.step(from: focused.id, by: offset, in: ids) { focus = next }
                        },
                        jump: { jump(focused.threadKey) },
                        peek: { peek = PeekTarget(key: focused.threadKey) })
                        // Each request is a view of its own: its card's state and its transcript go with it.
                        .id(focused.id)
                } else {
                    list(rows, counts: NeedsInbox.counts(all))
                }
            }
            .background(Theme.Palette.page)
            .navigationTitle("Needs you")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if focus != nil {
                        Button {
                            focus = nil
                        } label: {
                            Label("All requests", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                        }
                        .accessibilityIdentifier("needs-all")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("needs-close")
                }
            }
        }
        .tint(Theme.Palette.accent)
        .tracksNeeds(store)
        // The answered request leaves the list; the one after it takes its place.
        .onChange(of: ids) { old, new in
            if let focus { self.focus = NeedsInbox.advance(from: focus, old: old, new: new) }
        }
        .sheet(item: $peek) { target in
            ThreadPeekView(store: store, key: target.key, keepsTranscript: target.key == showing) { jump(target.key) }
        }
        .accessibilityIdentifier("needs-inbox")
    }

    private func jump(_ key: ThreadKey) {
        peek = nil
        dismiss()
        open(key)
    }

    private func list(_ rows: [InboxNeed], counts: [NeedFilter: Int]) -> some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if rows.isEmpty {
                    if center.loading, filter == .all || filter == .pullRequests || filter == .actions {
                        ProgressView().padding(.top, 80)
                    } else {
                        AllClear(filter: filter)
                    }
                }
                ForEach(rows) { need in
                    NeedRowCard(
                        need: need, live: store.hasCurrentSnapshot(need.hostId),
                        focus: { focus = need.id }, jump: { jump(need.threadKey) }, peek: { peek = PeekTarget(key: need.threadKey) })
                }
            }
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.vertical, 12)
        }
        .refreshable { await center.refresh(store: store) }
        .safeAreaInset(edge: .top, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(NeedFilter.allCases) { chip in
                        FilterChip(title: chip.title, count: counts[chip] ?? 0, selected: chip == filter) { filter = chip }
                            .accessibilityIdentifier("needs-filter-\(chip.rawValue)")
                    }
                }
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.vertical, 8)
            }
            .background(Theme.Palette.page)
        }
    }
}

/// The thread a peek sheet shows.
private struct PeekTarget: Identifiable {
    let key: ThreadKey
    var id: String { "\(key.host)/\(key.thread)" }
}

/// One of the inbox's filters: ink when chosen, an outline otherwise.
private struct FilterChip: View {
    let title: String
    let count: Int
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 6) {
                Text(title)
                if count > 0 {
                    Text("\(count)").monospacedDigit().opacity(0.7)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(selected ? Theme.Palette.card : Color.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(selected ? Theme.Palette.accent : Color.clear, in: Capsule())
            .overlay { if !selected { Capsule().stroke(Theme.Palette.controlBorder, lineWidth: 1) } }
            // The capsule is 36 pt tall; the touch reaches 44.
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count > 0 ? "\(title), \(count)" : title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// How pressing a request is: P0 in red, P1 in the amber of what waits, the rest quiet.
struct PriorityPill: View {
    let priority: NeedPriority

    var body: some View {
        Text(priority.label)
            .font(Theme.Typeface.badge)
            .foregroundStyle(ink)
            .padding(.horizontal, 7)
            .frame(minHeight: 20)
            .background(ground, in: Capsule())
            .accessibilityLabel("Priority \(priority.rawValue)")
    }

    private var ink: Color {
        switch priority {
        case .p0: Theme.Palette.error
        case .p1: Theme.Palette.needsYouInk
        case .p2: Theme.Palette.muted
        case .p3: Theme.Palette.subtle
        }
    }

    private var ground: Color {
        switch priority {
        case .p0: Theme.Palette.error.opacity(0.13)
        case .p1: Theme.Palette.needsYou
        case .p2, .p3: Theme.Palette.surface
        }
    }
}

/// A request's first line: how pressing, what kind, whether its computer
/// is out of reach, and how long it has waited.
private struct NeedMeta: View {
    let need: InboxNeed
    let live: Bool

    var body: some View {
        HStack(spacing: 8) {
            PriorityPill(priority: need.priority)
            Text(Self.kind(need))
                .font(Theme.Typeface.label)
                .foregroundStyle(Theme.Palette.muted)
            if !need.online || !live {
                Text(need.online ? "Connecting" : "Offline")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(need.online ? Theme.Palette.muted : Theme.Palette.error)
                    .padding(.horizontal, 7)
                    .frame(minHeight: 20)
                    .background((need.online ? Theme.Palette.surface : Theme.Palette.error.opacity(0.11)), in: Capsule())
                    .accessibilityIdentifier("needs-offline")
            }
            Spacer(minLength: 0)
            if let since = need.since {
                Text(Theme.age(since))
                    .font(Theme.Typeface.threadAge)
                    .foregroundStyle(Theme.Palette.subtle)
                    .accessibilityLabel("Waiting \(Theme.age(since))")
            }
        }
    }

    static func kind(_ need: InboxNeed) -> String {
        switch need.kind {
        case .question: "Question"
        case .approval: "Approval"
        case .pullRequest: "Pull request"
        case .action: "Action"
        case .decision: "Decision"
        }
    }
}

/// Where a request comes from, as a link to it: its computer's glyph, then
/// "warp · thread".
private struct ThreadJump: View {
    let need: InboxNeed
    let jump: () -> Void

    var body: some View {
        Button(action: jump) {
            HStack(spacing: 6) {
                HostGlyph(name: need.hostName, online: need.online, tint: HostGlyph.tint(need.hostId))
                if let warp = need.warpName {
                    Text(warp).foregroundStyle(need.warpColor.map(Theme.Palette.warp) ?? Theme.Palette.muted)
                    Text("·").foregroundStyle(Theme.Palette.subtle)
                }
                Text(need.threadTitle.isEmpty ? "Untitled" : need.threadTitle)
                    .foregroundStyle(Theme.Palette.muted)
                    .underline(color: Theme.Palette.quiet)
                Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
            .font(.footnote.weight(.medium))
            .lineLimit(1)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(need.threadTitle), on \(need.hostName)")
        .accessibilityIdentifier("needs-jump-\(need.id)")
    }
}

/// A request in the list: what it asks, where from, and for how long. A tap
/// shows it alone, where it is answered.
private struct NeedRowCard: View {
    let need: InboxNeed
    let live: Bool
    let focus: () -> Void
    let jump: () -> Void
    let peek: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: focus) {
                VStack(alignment: .leading, spacing: 8) {
                    NeedMeta(need: need, live: live)
                    Text(need.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    if let preview {
                        InlineText(preview)
                            .font(preview == command ? Theme.Typeface.codeSmall : Theme.Typeface.detail)
                            .foregroundStyle(Theme.Palette.muted)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("needs-row-\(need.id)")
            .accessibilityHint("Shows this request alone")
            HStack(spacing: 8) {
                ThreadJump(need: need, jump: jump)
                Spacer(minLength: 0)
                Button("Peek", action: peek)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Palette.muted)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityHint("Shows the end of the thread")
                    .accessibilityIdentifier("needs-peek-\(need.id)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 2)
        .background(Theme.Palette.card, in: Theme.shape(Theme.Radius.card))
        .overlay(Theme.shape(Theme.Radius.card).stroke(need.priority == .p0 ? Theme.Palette.error.opacity(0.35) : Theme.Palette.border, lineWidth: 1))
    }

    /// What an approval would run.
    private var command: String? {
        if case .approval(let item) = need.kind { item.text } else { nil }
    }

    /// A line or three under the title: the command, or the context's first lines.
    private var preview: String? {
        if let command { return command }
        guard let context = need.context?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty else { return nil }
        return String(context.prefix(280))
    }
}

/// Nothing waits.
private struct AllClear: View {
    let filter: NeedFilter

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Theme.Palette.success)
                .accessibilityHidden(true)
            Text("All clear").font(.title3.weight(.semibold))
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(Theme.Palette.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .padding(.horizontal, 24)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("needs-all-clear")
    }

    private var detail: String {
        switch filter {
        case .all: "Nothing is waiting on you. Your threads will ask here when they need you."
        case .questions: "No questions are waiting on you."
        case .approvals: "Nothing is waiting for your approval."
        case .pullRequests: "No pull requests are waiting on you."
        case .actions: "There is nothing for you to do by hand."
        }
    }
}

/// One request alone: where it comes from, what it says, its card to answer
/// it on, and at the foot which of how many it is, with the buttons to the
/// one before and after.
private struct NeedFocus: View {
    let need: InboxNeed
    let index: Int
    let count: Int
    let store: ThreadStore
    let keepsTranscript: Bool
    let step: (Int) -> Void
    let jump: () -> Void
    let peek: () -> Void

    /// An approval cut short for the list shows whole only from its transcript.
    private var cutShort: Bool {
        if case .approval(let item) = need.kind { item.textBytes != nil } else { false }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                NeedMeta(need: need, live: store.hasCurrentSnapshot(need.hostId))
                ThreadJump(need: need, jump: jump)
                // A pull request, an action and a decision say their context on their card.
                if need.row == nil, let context = need.context {
                    MarkdownView(text: context)
                    if let blocked = need.blockedOn {
                        Text("Blocked on \(blocked)").font(.footnote).foregroundStyle(Theme.Palette.muted)
                    }
                }
                RequestCard(need: need, store: store)
                HStack(spacing: 10) {
                    Button(action: peek) { Text("Peek chat tail").frame(maxWidth: .infinity) }
                        .buttonStyle(OutlineButtonStyle())
                        .accessibilityIdentifier("needs-peek")
                    Button(action: jump) { Text("Open thread").frame(maxWidth: .infinity) }
                        .buttonStyle(OutlineButtonStyle())
                        .accessibilityIdentifier("needs-open-thread")
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.vertical, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RequestSteps(
                index: index, count: count,
                previous: index > 0 ? { step(-1) } : nil,
                next: index + 1 < count ? { step(1) } : nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(Theme.Palette.page)
                .overlay(alignment: .top) { Rectangle().fill(Theme.Palette.border).frame(height: 0.5) }
        }
        .task(id: need.id) {
            guard cutShort else { return }
            store.ensureTranscript(need.threadKey)
        }
        .onDisappear {
            if cutShort, !keepsTranscript { store.releaseTranscript(need.threadKey) }
        }
        .accessibilityIdentifier("needs-focus")
    }
}
