import RiverPilotKit
import SwiftUI

/// The desktop's thread list: the same warps, marks and order, each
/// warp a card in its colour. A busy row also says what the thread is
/// doing, since a phone has no hover to ask.
struct ThreadListView: View {
    let model: AppModel
    @AppStorage("threadFocus") private var focus = ThreadFocus.all
    @State private var placement: Placement = .active
    @State private var unfolded: Set<String> = []
    @State private var scrolled = false
    /// The host and placement whose warps the arrange sheet shows.
    @State private var arranging: WarpArrangement?
    @State private var scopePicker: (isStop: Bool, hosts: [HostState])?
    @State private var stopTargets: [HostState]?
    @State private var confirming: PlacementEdit?
    @State private var reviewingMoves = false
    @State private var moveErrors: [ThreadKey: String] = [:]

    private var entries: [HostState] { model.knownComputerEntries }
    private var host: HostState? { model.isUnifiedSidebar ? nil : entries.first { $0.id == model.orderingHost } }
    private var shownHosts: [HostState] { model.isUnifiedSidebar ? entries : host.map { [$0] } ?? [] }

    private var recoverableDrafts: [ThreadKey] {
        let visible = Set(shownHosts.map(\.id))
        return model.store.composers.keys.filter { visible.contains($0.host) && model.store.needsDraftRecovery($0) }
            .sorted { ($0.host, $0.thread) < ($1.host, $1.thread) }
    }

    private var fallbackHostId: String? {
        (!model.isUnifiedSidebar && model.isDirectlyPaired(model.orderingHost) ? model.orderingHost : nil)
            ?? model.pairings.first?.hostId
    }

    private var orderingBinding: Binding<String> {
        Binding(
            get: { model.isUnifiedSidebar ? ThreadGrouping.allHosts : model.orderingHost },
            set: { model.chooseOrderingHost($0) })
    }

    var body: some View {
        let moves = model.store.placementUndo.visible
        VStack(spacing: 0) {
            threadList
                .frame(minHeight: 52) // Keep the root controls clear even with a long batch.
                .contentMargins(.bottom, moves.isEmpty ? Theme.Metrics.dockClearance : 8, for: .scrollContent)
            if !moves.isEmpty {
                PlacementUndoBar(store: model.store, moves: moves, expanded: $reviewingMoves)
                    .padding(.horizontal, Theme.Metrics.margin)
                    .padding(.top, 8)
                    .padding(.bottom, Theme.Metrics.dockHeight + 10)
                    .layoutPriority(1)
            }
        }
        .onChange(of: moves.count) { if moves.count < 2 { reviewingMoves = false } }
        .rootChrome(model: model, title: placement == .backlog ? "Backlog" : "Threads", scrolled: scrolled,
                    fadeHeight: moves.isEmpty ? 130 : 0) {
            Menu {
                sidebarOptions
            } label: {
                BarButtonLabel(systemImage: "line.3.horizontal.decrease")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Sidebar options")
            .accessibilityIdentifier("sidebar-options")
        }
    }

    private var threadList: some View {
        let store = model.store
        let chief = placement == .active ? model.chief : nil
        let pairedNames = Dictionary(model.pairings.map { ($0.hostId, $0.hostName) }, uniquingKeysWith: { first, _ in first })
        let directHostIds = model.directHostIds
        // The Chief of Staff is pinned above the list and keeps its row in it, as on the desktop.
        let sections = ThreadGrouping.byWarp(
            hosts: store.hosts, orderingHost: model.isUnifiedSidebar ? ThreadGrouping.allHosts : model.orderingHost,
            placement: placement, preferredOrderingHost: model.unifiedOrderingHost, pairedHostNames: pairedNames)
        let edits = store.placementEdits
        let families = sections.map { SidebarFocus.families($0.rows) }
        let rows = sections.flatMap(\.rows)
        let showHost = Set(rows.map(\.hostId)).count > 1
        let count = FleetCount(rows.map { row in
            FleetThread(hostId: row.hostId, hostName: row.hostName, thread: row.thread, alerts: row.attention == .waiting ? 1 : 0)
        })
        let parts = BarPart.threads(count)
        let needs = rows.filter { Urgency($0) <= .failed }.count
        let empty = ThreadListEmptyState.resolve(
            hosts: shownHosts, store: store, pairingStatuses: model.pairingStatuses,
            fallbackHostId: fallbackHostId, hasPairings: !model.pairings.isEmpty)
        let showSyncBanner = SyncBanner.shouldShow(hasRows: !sections.isEmpty, emptyState: empty)
        let settled = Date().addingTimeInterval(-SidebarFocus.foldIdle)
        return List {
            Group {
                RootHeader(
                    label: placement == .backlog ? "Backlog" : "Threads",
                    headline: rows.count == 1 ? "1 thread" : "\(rows.count) threads",
                    bar: parts, key: parts)
                if showSyncBanner {
                    SyncBanner(store: store, hosts: shownHosts, pairingStatuses: model.pairingStatuses)
                }
                if let notice = model.stopAllNotice {
                    HStack(spacing: 8) {
                        Text(notice).font(.caption).foregroundStyle(Theme.Palette.muted).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss", systemImage: "xmark") { model.clearStopAllNotice() }.labelStyle(.iconOnly).font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.subtle).buttonStyle(.plain)
                    }.padding(.vertical, 4).accessibilityIdentifier("stop-resume-notice")
                }
                if let chief, let thread = Fleet.ownedThreads(hosts: store.hosts).first(where: { $0.key == chief }) {
                    ChiefCard(chief: thread, waiting: NeedsYou.count(model: model)) { model.push(.thread(chief)) }
                        .padding(.horizontal, -4)
                        .padding(.bottom, 14)
                }
                // The card and the switch span the list's width, past the header's text inset.
                if placement == .active {
                    FocusSwitch(focus: $focus, needsYou: needs)
                        .padding(.horizontal, -4)
                }
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            ForEach(recoverableDrafts, id: \.self) { key in
                if let editor = store.composers[key], let owner = store.host(key.host) {
                    DisclosureGroup("Unsent draft · \(owner.name)") {
                        if editor.isUploading { ProgressView("Attaching…") }
                        if let error = editor.uploadError { Text(error).foregroundStyle(Theme.Palette.error) }
                        if !editor.recoveryText.isEmpty {
                            Text(verbatim: editor.recoveryText).textSelection(.enabled)
                            Button("Copy draft", systemImage: "doc.on.doc") { UIPasteboard.general.string = editor.recoveryText }
                        }
                    }
                }
            }
            if sections.isEmpty {
                emptyState(empty)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                let arranged = SidebarFocus.arrange(
                    families[index], focus: placement == .active ? focus : .all, unfolded: unfolded.contains(section.id), settledBefore: settled,
                    foldsIdle: placement == .active && model.foldIdleThreads)
                if focus == .all || !arranged.shown.isEmpty {
                    let refolds = model.foldIdleThreads && unfolded.contains(section.id) && arranged.quiet > SidebarFocus.foldAfter
                    Section {
                        // Threads in no warp are one plain card, as on the desktop; only a warp has a header.
                        if section.warpId != nil {
                            // Only a Mac that lets the phone reorder and rename warps offers the arrange sheet.
                            let arrange: (() -> Void)? = store.host(section.hostId)?.snapshot?.capabilities?.warpEdits == true
                                ? { arranging = WarpArrangement(hostId: section.hostId, placement: section.placement, sections: ThreadGrouping.byWarp(hosts: store.hosts, orderingHost: section.hostId, placement: section.placement)) }
                                : nil
                            ProjectHeader(section: section, families: families[index], fold: refolds, arrange: arrange) {
                                unfolded.remove(section.id)
                            }
                            .listRowBackground(Theme.Palette.tint(section.color))
                        }
                        ForEach(arranged.shown) { family in
                            ForEach(family.members, id: \.row.id) { member in
                                ThreadRowButton(model: model, row: member.row, depth: member.depth, showHost: showHost,
                                                moveError: moveErrors[member.row.key])
                                    .contextMenu { placementButtons(member.row, edits: edits[member.row.key] ?? []) }
                                    .accessibilityActions { placementButtons(member.row, edits: edits[member.row.key] ?? []) }
                                    .listRowBackground(Theme.Palette.tint(section.color))
                            }
                        }
                        if arranged.folded {
                            Button {
                                unfolded.insert(section.id)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(arranged.quiet == 1 ? "1 quiet thread" : "\(arranged.quiet) quiet threads")
                                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                                }
                                .font(.subheadline)
                                .foregroundStyle(Theme.Palette.muted)
                                .padding(.leading, 26)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Theme.Palette.tint(section.color))
                            .accessibilityIdentifier("fold-\(section.id)")
                        } else if refolds, section.warpId == nil {
                            Button {
                                unfolded.remove(section.id)
                            } label: {
                                HStack(spacing: 5) {
                                    Text("Show fewer")
                                    Image(systemName: "chevron.up").font(.caption2.weight(.semibold))
                                }
                                .font(.subheadline)
                                .foregroundStyle(Theme.Palette.muted)
                                .padding(.leading, 26)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Theme.Palette.tint(section.color))
                            .accessibilityIdentifier("fold-\(section.id)")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(14)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 0, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 40)
        .onScrolledPastHeader($scrolled)
        .sensoryFeedback(.selection, trigger: arranging?.id)
        .sheet(item: $arranging) { arrangement in
            ArrangeWarpsSheet(model: model, arrangement: arrangement)
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            scopePicker?.isStop == true ? "Choose which computer to stop" : "Choose which computer to resume",
            isPresented: Binding(get: { scopePicker != nil }, set: { if !$0 { scopePicker = nil } }), titleVisibility: .visible
        ) {
            if let picker = scopePicker {
                ForEach(picker.hosts) { target in
                    Button(StopAllReport.pickerLabel(host: target, allHosts: store.hosts, pairedHostNames: pairedNames, directHostIds: directHostIds)) {
                        applyScope(isStop: picker.isStop, targets: [target])
                    }
                }
                Button("All computers", role: picker.isStop ? .destructive : nil) {
                    applyScope(isStop: picker.isStop, targets: picker.hosts)
                }
            }
        }
        .alert("Stop all threads?", isPresented: Binding(get: { stopTargets != nil }, set: { if !$0 { stopTargets = nil } }), presenting: stopTargets) { targets in
            Button("Stop all", role: .destructive) {
                stopTargets = nil
                model.runStopOrResumeAll(isStop: true, targets: targets)
            }.accessibilityIdentifier("stop-all-confirm")
            Button("Cancel", role: .cancel) { stopTargets = nil }
        } message: { targets in Text(StopAllReport.confirmation(hosts: targets, allHosts: store.hosts, pairedHostNames: pairedNames, directHostIds: directHostIds)) }
        .alert(confirming?.to == .retired ? "Retire thread?" : "Move to Backlog?",
               isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { edit in
            Button("Cancel", role: .cancel) { confirming = nil }.keyboardShortcut(.defaultAction)
            Button(edit.label, role: edit.to == .retired ? .destructive : nil) {
                confirming = nil
                submit(edit)
            }
        } message: { edit in Text(edit.confirmation ?? "") }
        .onChange(of: placement) { moveErrors.removeAll() }
        .refreshable {
            moveErrors.removeAll()
            store.resync(host: model.isUnifiedSidebar ? nil : host?.id)
        }
    }

    @ViewBuilder
    private func placementButtons(_ row: ThreadRow, edits: [PlacementEdit]) -> some View {
        if row.thread.parent == nil, edits.first?.from == row.thread.placement {
            ForEach(edits, id: \.to) { edit in
                Button(edit.label, role: edit.to == .retired ? .destructive : nil) {
                    if edit.confirmation == nil { submit(edit) }
                    else { confirming = edit }
                }
            }
        }
    }

    private func submit(_ edit: PlacementEdit) {
        moveErrors[edit.key] = nil
        Task {
            do { try await model.store.applyPlacement(edit) }
            catch is PlacementRefused { moveErrors[edit.key] = "The computer declined the move." }
            catch is PlacementChanged { moveErrors[edit.key] = "The thread or connection changed. Check the list and try again." }
            catch RelayError.hostError(_, _, let reason) { moveErrors[edit.key] = reason }
            catch RelayError.notConnected { moveErrors[edit.key] = "Not sent. Reconnect and try again." }
            catch { moveErrors[edit.key] = "Couldn’t confirm the move. Refresh the list before trying again." }
        }
    }

    private func applyScope(isStop: Bool, targets: [HostState]) {
        scopePicker = nil
        if isStop { stopTargets = targets }
        else { model.runStopOrResumeAll(isStop: false, targets: targets) }
    }

    private func triggerStopOrResume(isStop: Bool, scope: ThreadListStopAllScope) {
        switch scope {
        case .disabled: break
        case .immediate(let targets): applyScope(isStop: isStop, targets: targets)
        case .choose(let hosts): scopePicker = (isStop: isStop, hosts: hosts)
        }
    }

    @ViewBuilder
    private var sidebarOptions: some View {
        let history = model.store.placementUndo
        if !history.moves.isEmpty {
            if let latest = history.latest {
                Button("Undo move of “\(latest.title)”", systemImage: "arrow.uturn.backward") {
                    model.store.undoPlacements([latest])
                }
            }
            Button("Review thread moves", systemImage: "clock.arrow.circlepath") {
                history.review()
                reviewingMoves = history.moves.count > 1
            }
            Divider()
        }
        let stopScope = ThreadListStopAllScope.resolve(model: model)
        Button("Stop all threads…") { triggerStopOrResume(isStop: true, scope: stopScope) }
            .disabled(stopScope == .disabled || model.stopAllBusy).accessibilityIdentifier("stop-all")
        Button("Resume stopped threads") { triggerStopOrResume(isStop: false, scope: stopScope) }
            .disabled(stopScope == .disabled || model.stopAllBusy).accessibilityIdentifier("resume-all")
        Divider()
        let missing = !model.isUnifiedSidebar && !entries.contains { $0.id == model.orderingHost }
        if entries.count > 1 || missing {
            Picker("Computers", selection: orderingBinding) {
                Text("All computers").tag(ThreadGrouping.allHosts)
                if missing { Text("Saved sidebar").tag(model.orderingHost) }
                ForEach(entries) { entry in
                    Text(ThreadHostAvailability.cleanHostDisplayName(entry.name) ?? "A computer").tag(entry.id)
                }
            }
            .accessibilityIdentifier("sidebar-host")
        }
        Picker("Placement", selection: $placement) {
            Text("Active").tag(Placement.active)
            Text("Backlog").tag(Placement.backlog)
        }
        .accessibilityIdentifier("sidebar-placement")
    }

    @ViewBuilder
    private func emptyState(_ state: ThreadListEmptyState) -> some View {
        switch state {
        case .syncing:
            ContentUnavailableView("Syncing threads…", systemImage: "arrow.triangle.2.circlepath")
                .accessibilityIdentifier("threads-loading")
        case .connecting:
            ContentUnavailableView("Connecting…", systemImage: "network")
                .accessibilityIdentifier("threads-loading")
        case .unavailable(let retryHostId):
            ContentUnavailableView {
                Label("Threads unavailable", systemImage: "tray")
            } description: {
                Text("Try loading this list again.")
            } actions: {
                Button("Retry") { model.store.resync(host: retryHostId) }.accessibilityIdentifier("threads-retry")
            }
            .accessibilityIdentifier("threads-unavailable")
        case .offline(let retryHostId):
            ContentUnavailableView {
                Label(shownHosts.count > 1 ? "Computers offline" : "Computer offline", systemImage: "wifi.slash")
            } description: {
                Text("Your threads will appear once the connection returns.")
            } actions: {
                Button("Retry") {
                    model.reconnect(hostId: retryHostId)
                    model.store.resync(host: retryHostId)
                }
                .accessibilityIdentifier("threads-retry")
            }
            .accessibilityIdentifier("threads-unavailable")
        case .empty:
            ContentUnavailableView(
                "No threads", systemImage: "tray",
                description: Text(placement == .backlog ? "Threads moved to the backlog appear here." : "Threads you start on your computer appear here.")
            )
            .accessibilityIdentifier("threads-empty")
        }
    }
}

/// All, or only what waits on the user, with their counts; the Needs you
/// count in amber. The desktop's switch.
private struct FocusSwitch: View {
    @Binding var focus: ThreadFocus
    let needsYou: Int

    var body: some View {
        // Only Needs you carries a count, since the headline already counts every thread.
        PillSwitch(selection: $focus, name: "focus", segments: [
            .init(value: .all, title: "All"), .init(value: .needsYou, title: "Needs you", count: needsYou),
        ])
    }
}

/// A capsule of segments, one chosen: what a root page's list shows.
/// Each is named `name-value` for tests.
struct PillSwitch<Value: RawRepresentable<String> & Hashable>: View {
    struct Segment {
        let value: Value
        let title: String
        var count: Int?
    }

    @Binding var selection: Value
    let name: String
    let segments: [Segment]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(segments, id: \.value) { segment($0) }
        }
        .padding(3)
        .background(Color.primary.opacity(0.07), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(name)
    }

    private func segment(_ item: Segment) -> some View {
        let selected = selection == item.value
        return Button {
            withAnimation(.snappy(duration: 0.2)) { selection = item.value }
        } label: {
            HStack(spacing: 6) {
                Text(item.title).font(.subheadline.weight(selected ? .semibold : .medium))
                if let count = item.count {
                    Text("\(count)")
                        .font(.caption.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .frame(minWidth: 20, minHeight: 20)
                        .foregroundStyle(Theme.Palette.muted)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .foregroundStyle(selected ? Color.primary : Theme.Palette.muted)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background {
                if selected { Capsule().fill(Theme.Palette.card).shadow(color: .black.opacity(0.1), radius: 3, y: 1) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.count.map { "\(item.title), \($0)" } ?? item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("\(name)-\(item.value.rawValue)")
    }
}

/// A warp's name with its dot, its counts as marks, and, once unfolded,
/// a control to fold its quiet threads again.
private struct ProjectHeader: View {
    let section: WarpSection
    let families: [ThreadFamily]
    let fold: Bool
    /// Opens the sheet that reorders and renames the Mac's warps; a long press calls it.
    let arrange: (() -> Void)?
    let refold: () -> Void

    var body: some View {
        let rows = families.flatMap(\.members).map(\.row)
        let marks: [(ThreadMark, Int, FleetState)] = [
            (ThreadMark(status: .waiting, unread: false), rows.filter { $0.attention == .waiting }.count, .needsYou),
            (
                ThreadMark(status: .failed, unread: false),
                rows.filter { $0.attention != .waiting && ($0.thread.status == .failed || $0.thread.status == .disconnected) }.count,
                .stopped
            ),
            (ThreadMark(status: .running, unread: false), rows.filter { $0.attention == .running }.count, .working),
            (ThreadMark(status: .idle, unread: true), rows.filter { $0.attention == .unread }.count, .finished),
        ]
        HStack(spacing: 8) {
            if let color = section.color {
                Circle().fill(Theme.Palette.warp(color)).frame(width: 9, height: 9)
            }
            Text(section.title).font(.headline).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                ForEach(Array(marks.enumerated()), id: \.offset) { _, entry in
                    if entry.1 > 0 {
                        HStack(spacing: 2) {
                            StatusMark(mark: entry.0).scaleEffect(0.8)
                            Text("\(entry.1)").font(.footnote.weight(.medium)).monospacedDigit().foregroundStyle(Theme.Palette.muted)
                        }
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(marks.filter { $0.1 > 0 }.map { $0.2.phrase($0.1) }.joined(separator: ", "))
            if fold {
                Button(action: refold) {
                    Image(systemName: "chevron.up").font(.caption.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fold quiet threads")
            }
        }
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) { arrange?() }
        .accessibilityAction(named: "Arrange warps") { arrange?() }
    }
}

/// A thread as a row: its mark, its title, what it is doing, and when it
/// was last used. Swipe for Read or Unread, and Stop while it works.
struct ThreadRowButton: View {
    let model: AppModel
    let row: ThreadRow
    let depth: Int
    let showHost: Bool
    var moveError: String?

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
        let activityText = [activity.label, showHost && !row.hostName.isEmpty ? row.hostName : nil].compactMap { $0 }.joined(separator: " · ")
        let detail = store.moving.contains(row.key) ? "Moving…" : moveError ?? activityText
        let state = FleetState(thread, needsYou: row.attention == .waiting)
        Button {
            model.push(.thread(ThreadKey(host: row.hostId, thread: row.thread.id)))
        } label: {
            HStack(alignment: .top, spacing: 10) {
                StatusMark(mark: row.mark).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.title.isEmpty ? "Untitled" : thread.title)
                        .font(thread.unread ? Theme.Typeface.rowTitleUnread : Theme.Typeface.rowTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !detail.isEmpty {
                        Text(detail).font(Theme.Typeface.detail)
                            .foregroundStyle(moveError == nil ? Theme.Palette.muted : Theme.Palette.error)
                            .lineLimit(moveError == nil ? 1 : nil)
                    }
                }
                Spacer(minLength: 8)
                if let used = thread.lastUsed {
                    Text(Theme.shortTime(used)).font(.footnote).foregroundStyle(Theme.Palette.subtle).monospacedDigit()
                }
            }
            .padding(.leading, CGFloat(min(depth, 4)) * 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(thread: thread, state: state, detail: detail))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("thread-\(row.thread.id)")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if thread.isRunning {
                Button {
                    Task { await store.act(host: row.hostId, .stop(threadId: thread.id)) }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .tint(Theme.Palette.error)
            }
            Button {
                Task { await store.act(host: row.hostId, .setUnread(threadId: thread.id, unread: !thread.unread)) }
            } label: {
                Label(thread.unread ? "Read" : "Unread", systemImage: thread.unread ? "checkmark" : "circle.fill")
            }
            .tint(Theme.Palette.accent)
        }
    }

    private func accessibilityLabel(thread: RiverPilotThread, state: FleetState, detail: String) -> String {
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
        return [thread.title.isEmpty ? "Untitled" : thread.title, word, detail.isEmpty ? nil : detail].compactMap { $0 }.joined(separator: ", ")
    }
}

/// The Chief of Staff, pinned above the list: the thread that runs the others
/// and tells the user what needs them, larger than a row, with how many
/// threads wait on the user. A tap opens its conversation.
private struct ChiefCard: View {
    let chief: FleetThread
    let waiting: Int
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: "shield.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Theme.Palette.page)
                    .frame(width: 46, height: 46)
                    .background(Theme.Palette.accent, in: Circle())
                    .overlay(alignment: .bottomTrailing) {
                        StatusMark(mark: chief.mark)
                            .scaleEffect(0.8)
                            .padding(3)
                            .background(Theme.Palette.card, in: Circle())
                            .offset(x: 4, y: 4)
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(chief.thread.title.isEmpty ? "Chief of Staff" : chief.thread.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(chief.activity.label ?? "Runs your threads and tells you what needs you")
                        .font(Theme.Typeface.detail)
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if waiting > 0 {
                    Text("\(waiting)")
                        .font(.footnote.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.Palette.needsYouInk)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 24)
                        .background(Theme.Palette.needsYou, in: Capsule())
                }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
            .padding(16)
            .background(Theme.Palette.card.mix(with: Theme.Palette.accent, by: 0.06), in: Theme.shape(Theme.Radius.card))
            .overlay(Theme.shape(Theme.Radius.card).stroke(Theme.Palette.border, lineWidth: 0.5))
            .contentShape(Theme.shape(Theme.Radius.card))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(waiting > 0 ? "\(waiting) need you" : "")
        .accessibilityIdentifier("chief-card")
    }
}

/// Resolves whether Stop All / Resume acts immediately on one host or opens a scope picker.
enum ThreadListStopAllScope: Equatable {
    case disabled, immediate([HostState]), choose([HostState])

    @MainActor
    static func resolve(model: AppModel) -> Self {
        let store = model.store
        let online = store.hosts.filter {
            $0.online && (store.hostConnections[$0.id] ?? model.pairingStatuses[$0.id]?.state ?? store.connection) == .open
        }.sorted { $0.id < $1.id }
        if !model.isUnifiedSidebar { return online.first(where: { $0.id == model.orderingHost }).map { .immediate([$0]) } ?? .disabled }
        if model.knownComputerEntries.count <= 1 { return online.first.map { .immediate([$0]) } ?? .disabled }
        return online.isEmpty ? .disabled : (online.count == 1 ? .immediate(online) : .choose(online))
    }

    @MainActor
    static func execute(
        isStop: Bool, targets: [HostState], store: ThreadStore, pairedNames: [String: String] = [:],
        perHostTimeout: Duration = ThreadStore.stopAllPerHostTimeout
    ) async -> String {
        if targets.count == 1 {
            do {
                return isStop
                    ? StopAllReport.stopped(try await store.stopAll(host: targets[0].id, perHostTimeout: perHostTimeout), hosts: store.hosts, pairedHostNames: pairedNames)
                    : StopAllReport.resumed(try await store.resumeAll(host: targets[0].id, perHostTimeout: perHostTimeout), hosts: store.hosts, pairedHostNames: pairedNames)
            } catch is CancellationError where Task.isCancelled {
                return ""
            } catch {
                let label = ThreadHostAvailability.cleanHostDisplayName(targets[0].name) ?? "The computer"
                return "\(label) did not confirm it: \(ThreadStore.hostFailureReason(error))"
            }
        }
        if isStop {
            let (ok, res) = await store.stopAll(hosts: targets, perHostTimeout: perHostTimeout)
            return StopAllReport.stoppedAll(succeeded: ok, result: res, hosts: store.hosts, pairedHostNames: pairedNames)
        }
        let (ok, res) = await store.resumeAll(hosts: targets, perHostTimeout: perHostTimeout)
        return StopAllReport.resumedAll(succeeded: ok, result: res, hosts: store.hosts, pairedHostNames: pairedNames)
    }
}

/// Never returns `.empty` ("No threads") while the host has no snapshot and is connecting, syncing, or offline.
enum ThreadListEmptyState: Equatable {
    case syncing, connecting, empty
    case unavailable(retryHostId: String?)
    case offline(retryHostId: String?)

    @MainActor
    fileprivate static func effectiveConnection(
        for hostId: String,
        store: ThreadStore,
        pairingStatuses: [String: PairingConnectionStatus]
    ) -> ConnectionState {
        store.hostConnections[hostId] ?? pairingStatuses[hostId]?.state ?? store.connection
    }

    /// Whether `hostId`'s `.connecting` state comes solely from automatic background retries rather
    /// than an initial connect or an explicit user/foreground reconnect. Proxied computers have no
    /// direct slot entry, so once their hub drops from `hostConnections` they fall back to the
    /// aggregate connection and inherit retrying from the active pairing slots.
    @MainActor
    fileprivate static func isBackgroundRetrying(
        for hostId: String?,
        store: ThreadStore,
        pairingStatuses: [String: PairingConnectionStatus]
    ) -> Bool {
        if let hostId {
            if let status = pairingStatuses[hostId] { return status.retrying }
            if store.hostConnections[hostId] != nil { return false }
        }
        let connecting = pairingStatuses.values.filter { $0.state == .connecting }
        if !connecting.isEmpty { return connecting.allSatisfy(\.retrying) }
        return !pairingStatuses.isEmpty && pairingStatuses.values.allSatisfy(\.retrying)
    }

    @MainActor
    static func resolve(
        hosts: [HostState],
        store: ThreadStore,
        pairingStatuses: [String: PairingConnectionStatus] = [:],
        fallbackHostId: String? = nil,
        hasPairings: Bool = false
    ) -> ThreadListEmptyState {
        if hosts.isEmpty {
            let state = fallbackHostId.map {
                effectiveConnection(for: $0, store: store, pairingStatuses: pairingStatuses)
            } ?? store.connection
            let retrying = isBackgroundRetrying(for: fallbackHostId, store: store, pairingStatuses: pairingStatuses)
            if state == .connecting && !retrying { return .connecting }
            if hasPairings { return .offline(retryHostId: fallbackHostId) }
            if case .offline = state { return .offline(retryHostId: fallbackHostId) }
            return .empty
        }
        if hosts.contains(where: { effectiveConnection(for: $0.id, store: store, pairingStatuses: pairingStatuses) == .open && $0.online && $0.error == nil && (store.isSyncing(host: $0.id) || $0.snapshot == nil) }) { return .syncing }
        if hosts.contains(where: { $0.snapshot == nil && $0.error == nil && effectiveConnection(for: $0.id, store: store, pairingStatuses: pairingStatuses) == .connecting && !isBackgroundRetrying(for: $0.id, store: store, pairingStatuses: pairingStatuses) }) { return .connecting }
        let anySnapshot = hosts.contains { $0.snapshot != nil && $0.error == nil }
        let errored = hosts.filter { $0.error != nil }
        if !anySnapshot, !errored.isEmpty { return .unavailable(retryHostId: errored.count == 1 ? errored[0].id : nil) }
        if !anySnapshot { return .offline(retryHostId: hosts.count == 1 ? hosts[0].id : nil) }
        return .empty
    }

    @MainActor
    static func resolve(
        host: HostState?, store: ThreadStore, pairingStatuses: [String: PairingConnectionStatus] = [:],
        fallbackHostId: String? = nil, hasPairings: Bool = false
    ) -> ThreadListEmptyState {
        resolve(hosts: host.map { [$0] } ?? [], store: store, pairingStatuses: pairingStatuses, fallbackHostId: fallbackHostId, hasPairings: hasPairings)
    }
}

/// A concise, prominent sync state indicator from real connection + snapshot state.
struct SyncBanner: View {
    let store: ThreadStore
    let hosts: [HostState]
    var pairingStatuses: [String: PairingConnectionStatus] = [:]

    init(store: ThreadStore, hosts: [HostState], pairingStatuses: [String: PairingConnectionStatus] = [:]) {
        self.store = store; self.hosts = hosts; self.pairingStatuses = pairingStatuses
    }
    init(store: ThreadStore, host: HostState?, pairingStatuses: [String: PairingConnectionStatus] = [:]) {
        self.store = store; self.hosts = host.map { [$0] } ?? []; self.pairingStatuses = pairingStatuses
    }

    /// Suppresses the banner when the empty state already displays sync/connect/offline status.
    static func shouldShow(hasRows: Bool, emptyState: ThreadListEmptyState) -> Bool {
        hasRows || emptyState == .empty
    }

    var body: some View {
        let label = syncLabel
        if !label.isEmpty {
            if isBusy {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.Palette.card, in: shape)
                .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                .padding(.bottom, 10)
                .accessibilityIdentifier("sync-banner")
            } else {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(isError ? Theme.Palette.error : Theme.Palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("sync-banner")
            }
        }
    }

    var isBusy: Bool { !syncingHosts.isEmpty || !connectingHosts.isEmpty }
    private var isError: Bool { !isBusy && hosts.contains { $0.error != nil } }

    private func activeConnection(for host: HostState) -> ConnectionState {
        ThreadListEmptyState.effectiveConnection(for: host.id, store: store, pairingStatuses: pairingStatuses)
    }

    private var syncingHosts: [HostState] {
        hosts.filter {
            activeConnection(for: $0) == .open && $0.online && $0.error == nil
                && ($0.snapshot == nil || store.isSyncing(host: $0.id) || !store.isSynced(host: $0.id))
        }
    }

    private var connectingHosts: [HostState] {
        hosts.filter { !$0.online && $0.error == nil && activeConnection(for: $0) == .connecting && !ThreadListEmptyState.isBackgroundRetrying(for: $0.id, store: store, pairingStatuses: pairingStatuses) }
    }

    var syncLabel: String {
        guard !hosts.isEmpty else { return "" }
        let multi = hosts.count > 1
        let syncing = syncingHosts
        if !syncing.isEmpty {
            if syncing.count > 1 { return "Syncing \(syncing.count) computers…" }
            let name = multi ? ThreadHostAvailability.cleanHostDisplayName(syncing[0].name) : nil
            return name.map { "Syncing \($0)…" } ?? "Syncing…"
        }
        let connecting = connectingHosts
        if !connecting.isEmpty {
            if !multi { return "Connecting…" }
            return connecting.count == 1 ? (ThreadHostAvailability.cleanHostDisplayName(connecting[0].name).map { "Connecting to \($0)…" } ?? "Connecting…") : "Connecting to \(connecting.count) computers…"
        }
        let errored = hosts.filter { $0.error != nil }
        if !errored.isEmpty {
            if !multi { return "Sync error" }
            return errored.count == 1 ? (ThreadHostAvailability.cleanHostDisplayName(errored[0].name).map { "Couldn’t sync \($0)" } ?? "Sync error") : "Sync error on \(errored.count) computers"
        }
        let offline = hosts.filter { !$0.online || activeConnection(for: $0) != .open }
        if !offline.isEmpty {
            if !multi || offline.count == hosts.count { return "Offline" }
            return offline.count == 1 ? (ThreadHostAvailability.cleanHostDisplayName(offline[0].name).map { "\($0) offline" } ?? "1 computer offline") : "\(offline.count) computers offline"
        }
        return "Up to date"
    }
}
