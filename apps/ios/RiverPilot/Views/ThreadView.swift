import PhotosUI
import RiverPilotKit
import SwiftUI
import UniformTypeIdentifiers

struct ThreadView: View {
    let model: AppModel
    let key: ThreadKey
    /// Single entry point for pairing an unpaired owning host; defaults to `model.pairHost`.
    var onPairHost: ((String, String?) -> Void)?
    @State private var voice = Dictation()
    private var uploading: Bool { store.composers[key]?.isUploading == true }
    private var draft: ComposerDraft {
        get { store.composers[key]?.draft ?? ComposerDraft() }
        nonmutating set { if thread != nil { store.editComposer(key).draft = newValue } }
    }
    private var draftBinding: Binding<ComposerDraft> { Binding(get: { draft }, set: { draft = $0 }) }
    @State private var attacher = ComposerAttacher()
    @State private var stopAction = ActionSubmission()
    @State private var atBottom = true
    @State private var visibleEntryID: String?
    @State private var keeper = RowKeeper()
    @State private var follower = BottomFollowBox()
    @State private var selectedWork: WorkSelection?
    @State private var showingModelSheet = false
    @FocusState private var composerFocused: Bool

    private func questionDraft(for requestID: String) -> ComposerDraft {
        store.composers[key]?.questionDraft(for: requestID) ?? ComposerDraft()
    }

    private func isRequestPending(_ requestID: String) -> Bool {
        guard let snapshot = host?.snapshot else { return false }
        return DockedRequests.pending(threadID: key.thread, snapshot: snapshot, shown: store.transcript(key).shown)
            .contains { $0.id == requestID }
    }

    private var activeComposerAnswerID: String? {
        guard let snapshot = host?.snapshot else { return nil }
        let pending = DockedRequests.pending(threadID: key.thread, snapshot: snapshot, shown: store.transcript(key).shown)
        let target = DockedRequests.resolve(
            pending: pending,
            selectedID: store.composers[key]?.selectedDockedRequestID,
            isCollapsed: store.composers[key]?.isDockedCollapsed ?? false
        )?.composerTarget
        return target?.singleQuestion == nil ? nil : target?.id
    }

    private func questionDraftBinding(for requestID: String) -> Binding<ComposerDraft> {
        Binding(
            get: { questionDraft(for: requestID) },
            set: {
                guard thread != nil, isRequestPending(requestID) else { return }
                store.editComposer(key).setQuestionDraft($0, for: requestID)
            }
        )
    }

    private var store: ThreadStore { model.store }
    private var host: HostState? { store.host(key.host) }
    private var thread: RiverPilotThread? { host?.thread(key.thread) }
    private var isUnpairedHost: Bool {
        ThreadHostAvailability.isUnpairedHost(
            hostId: key.host,
            hosts: store.hosts,
            pairedHostIds: Set(model.pairings.map(\.hostId)),
            connection: store.connection)
    }
    private var ownerHostName: String? {
        ThreadHostAvailability.ownerHostName(
            hostId: key.host,
            threadId: key.thread,
            hosts: store.hosts,
            pairedName: model.pairing(for: key.host)?.hostName)
    }
    private var fallbackTitle: String? {
        ThreadHostAvailability.threadTitle(threadId: key.thread, hosts: store.hosts)
    }
    enum UnavailableState: Equatable {
        case unavailable
        case hostNotPaired(hostId: String, hostName: String?)
        case waitingForHost
        case loading
        case gone

        var title: String {
            switch self {
            case .unavailable: "Thread unavailable"
            case .hostNotPaired: "Computer not paired"
            case .waitingForHost: "Waiting for this thread's host…"
            case .loading: "Loading…"
            case .gone: "This thread no longer exists."
            }
        }

        var description: String? {
            switch self {
            case .hostNotPaired(_, let hostName):
                "This thread is on \(hostName ?? "another computer"), which isn’t paired with this phone."
            case .unavailable, .waitingForHost, .loading, .gone:
                nil
            }
        }

        var actionTitle: String? {
            switch self {
            case .hostNotPaired: "Add this computer"
            case .unavailable, .waitingForHost, .loading, .gone: nil
            }
        }
    }

    var unavailableState: UnavailableState {
        if host?.error != nil { return .unavailable }
        if isUnpairedHost { return .hostNotPaired(hostId: key.host, hostName: ownerHostName) }
        if host == nil { return .waitingForHost }
        if host?.snapshot == nil { return .loading }
        return .gone
    }

    func triggerPairHost(hostId: String, hostName: String?) {
        if let onPairHost {
            onPairHost(hostId, hostName)
        } else {
            model.pairHost(hostId: hostId, hostName: hostName)
        }
    }

    /// The thread's open pull request: the one checked last, when it has several.
    private var pullRequest: DashboardPR? {
        model.dashboard.pullRequests(store: store).filter { $0.threadKey == key }
            .max { ($0.pr.lastCheckedAt ?? "") < ($1.pr.lastCheckedAt ?? "") }?.pr
    }

    var body: some View {
        VStack(spacing: 0) {
            if let host, let snapshot = host.snapshot, let thread {
                conversation(host: host, snapshot: snapshot, thread: thread)
            } else {
                let state = unavailableState
                switch state {
                case .unavailable:
                    ContentUnavailableView(state.title, systemImage: "arrow.clockwise")
                case .hostNotPaired(let hostId, let hostName):
                    ContentUnavailableView {
                        Label(state.title, systemImage: "desktopcomputer")
                    } description: {
                        if let description = state.description {
                            Text(description)
                        }
                    } actions: {
                        if let actionTitle = state.actionTitle {
                            Button(actionTitle) { triggerPairHost(hostId: hostId, hostName: hostName) }
                                .buttonStyle(InkButtonStyle())
                                .accessibilityIdentifier("add-thread-computer")
                        }
                    }
                    .accessibilityIdentifier("thread-host-not-paired")
                case .waitingForHost, .loading, .gone:
                    ContentUnavailableView(state.title, systemImage: "clock")
                }
            }
        }
        .background(Theme.Palette.page)
        .toolbarBackground(Theme.Palette.page, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationTitle(thread?.title ?? fallbackTitle ?? "Thread")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let thread {
                    let label = ThreadTitle.syncLabel(store: store, host: host, key: key)
                    ThreadTitle(thread: thread, state: state(thread), project: project(thread), syncLabel: label)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if host?.error != nil {
                    Button("Retry", systemImage: "arrow.clockwise") { store.resync(host: key.host) }
                        .labelStyle(.iconOnly)
                        .disabled(host?.online != true)
                        .accessibilityIdentifier("retry-thread")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let thread { threadMenu(thread) }
            }
        }
        .onChange(of: thread?.status) { _, status in
            if status?.isBusy != true { stopAction.reconcile(effectConfirmed: true) }
        }
        .sheet(item: $selectedWork, onDismiss: {
            store.setTranscriptAnchor(key, entryID: atBottom ? nil : visibleEntryID)
        }) { work in
            NavigationStack {
                TranscriptWorkView(model: model, key: key, workID: work.id, itemIDs: work.itemIDs)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { selectedWork = nil } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Done")
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Theme.Palette.card)
        }
        .sheet(isPresented: $showingModelSheet) {
            if let thread {
                ModelSheet(store: store, key: key, thread: thread)
                    .presentationBackground(Theme.Palette.page)
            }
        }
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
                if CommandLine.arguments.contains("-dictation-media-draft"), draft.isEmpty, draft.generation == 0 {
                    draft = ComposerDraft(text: "typed", attachments: [
                        Attachment(path: "/fixtures/movie.mp4", name: "movie.mp4", mediaType: "video/mp4"),
                        Attachment(path: "/fixtures/photo.png", name: "photo.png", mediaType: "image/png"),
                    ])
                }
            #endif
            if !atBottom { store.setTranscriptAnchor(key, entryID: visibleEntryID) }
            store.ensureTranscript(key)
        }
        .onChange(of: host?.syncGeneration) { _, _ in
            store.ensureTranscript(key)
            stopAction.reconcile(effectConfirmed: thread?.isRunning != true)
        }
        .onDisappear {
            store.composers[key]?.uploadError = nil
            store.releaseTranscript(key)
        }
        .environment(voice)
        .environment(\.attachmentSource, AttachmentSource(store: store, host: key.host, cwd: thread?.cwd))
        // Sheets can cover the controls without making the thread disappear.
        .onChange(of: selectedWork != nil || showingModelSheet || attacher.pickingFiles || attacher.pickingPhotos) { voice.interrupt() }
        .onChange(of: model.offeredLink != nil || model.showingOffline || model.showingAddComputer) { voice.interrupt() }
        .photosPicker(
            isPresented: $attacher.pickingPhotos,
            selection: $attacher.selectedPhotos,
            maxSelectionCount: 10,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: attacher.selectedPhotos) { _, picked in
            guard !picked.isEmpty else { return }
            attacher.uploadPhotos(picked, host: key.host, store: store, session: store.editComposer(key))
        }
        .fileImporter(
            isPresented: $attacher.pickingFiles,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            attacher.uploadFiles(result, host: key.host, store: store, session: store.editComposer(key))
        }
    }

    @ViewBuilder
    private func conversation(host: HostState, snapshot: Snapshot, thread: RiverPilotThread) -> some View {
        let transcript = store.transcript(key)
        let queued = snapshot.queued.filter { $0.threadId == key.thread && $0.isOwnPrompt }
        let steering = queued.filter(\.isSteering)
        let afterTurn = queued.filter { !$0.isSteering }
        let pending = store.pending[key] ?? []
        let sendingNow = pending.filter { $0.command == nil }
        let outboxed = pending.filter { $0.command != nil }
        let titles = snapshot.titles
        let queuedIds = Set(queued.map(\.id))
        let entries = queuedIds.isEmpty ? transcript.shown : ArraySlice(transcript.shown.filter { entry in
            if case .item(let item) = entry { return item.kind != .user || !queuedIds.contains(item.id) }
            return true
        })
        let pendingRequests = DockedRequests.pending(threadID: key.thread, snapshot: snapshot, shown: entries)
        let pendingRequestIDs = Set(pendingRequests.map(\.id))
        let dockedSelection = DockedRequests.resolve(
            pending: pendingRequests,
            selectedID: store.composers[key]?.selectedDockedRequestID,
            isCollapsed: store.composers[key]?.isDockedCollapsed ?? false
        )
        let byId = Self.workItems(entries, in: transcript.items)
        let working = thread.isRunning && dockedSelection == nil && !entries.contains { entry in
            if case .work(_, _, let running) = entry { return running }
            if case .item(let item) = entry { return item.isPendingRequest }
            return false
        }
        let summaries: Set<String> =
            transcript.loaded ? [] : Set(transcript.items.filter { $0.kind == .tool && $0.tool == nil }.map(\.id))
        let latestNotification = entries.last { entry in
            if case .item(let item) = entry { return item.notification == true }
            return false
        }?.id

        if let pullRequest {
            PullRequestStrip(pr: pullRequest)
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.vertical, 6)
        }
        ScrollViewReader { proxy in
            ScrollView {
                // Not LazyVStack: on a long, busy thread its layout never settles once the user scrolls up, and the app hangs.
                VStack(alignment: .leading, spacing: Theme.Metrics.entryGap) {
                    if transcript.hidesEarlier || transcript.before != nil {
                        let fetching = transcript.loading && !transcript.hidesEarlier
                        Button(fetching ? "Loading…" : "Load earlier") {
                            if transcript.hidesEarlier { store.revealEarlier(key) } else { store.loadEarlier(key) }
                        }
                            .disabled(fetching)
                            .font(.footnote)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("load-earlier")
                    }
                    if !transcript.loaded, transcript.items.isEmpty, transcript.loading {
                        Text("Loading messages…").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                    if transcript.error != nil {
                        Button(transcript.loaded ? "Refresh messages" : "Retry loading messages") { store.resync(host: key.host) }
                            .font(.footnote)
                            .disabled(!host.online)
                            .accessibilityIdentifier("retry-messages")
                    }
                    ForEach(entries) { entry in
                        Group {
                        switch entry {
                        case .item(let item) where pendingRequestIDs.contains(item.id):
                            Color.clear.frame(height: 0).id(item.id)
                        case .item(let item):
                            MessageView(item: item, hostId: key.host, store: store, fromTitle: item.from.flatMap { titles[$0] }, onOpenThread: { model.open(host: key.host, thread: $0) })
                                .disabled(item.isPendingRequest && !transcript.loaded && !host.online)
                                .id(item.id)
                        case .work(let id, let itemIDs, let running):
                            Button {
                                store.setTranscriptAnchor(key, entryID: entry.id)
                                selectedWork = WorkSelection(id: id, itemIDs: itemIDs)
                            } label: {
                                WorkLine(
                                    summary: WorkSummary(items: itemIDs.compactMap { byId[$0] }),
                                    live: running && thread.isRunning)
                            }
                            .buttonStyle(.plain)
                            .disabled(itemIDs.contains(where: summaries.contains))
                            .accessibilityIdentifier("work-\(id)")
                            .accessibilityHint("Open work details")
                            .id(entry.id)
                        }
                        }
                        .background {
                            Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { frame in
                                if let anchor = keeper.moved(entry.id, to: frame) { proxy.scrollTo(entry.id, anchor: anchor) }
                            }
                        }
                        .onDisappear { keeper.gone(entry.id) }
                    }
                    if working {
                        WorkLine(summary: WorkSummary(items: []), live: true).accessibilityIdentifier("working")
                    }
                    ForEach(steering) { message in
                        UserBubble(
                            text: message.prompt,
                            note: message.isSending ? "Sending…" : "Joining turn",
                            attachments: message.attachments ?? []
                        )
                            .padding(.top, Theme.Metrics.turnGap)
                            .accessibilityHint("Joins this turn")
                            .accessibilityIdentifier("steering-\(message.id)")
                    }
                    ForEach(sendingNow) { send in
                        pendingRow(send, host: host)
                    }
                    ForEach(afterTurn) { message in
                        UserBubble(
                            text: message.prompt,
                            note: message.isEditing ? "Being edited" : "Queued",
                            attachments: message.attachments ?? []
                        )
                            .padding(.top, Theme.Metrics.turnGap)
                            .accessibilityHint(message.isEditing ? "Being edited on another device" : "Goes after this turn")
                            .accessibilityIdentifier("queued-\(message.id)")
                    }
                    ForEach(outboxed) { send in
                        pendingRow(send, host: host)
                    }
                    if thread.status == .failed || thread.status == .disconnected {
                        StoppedBanner(disconnected: thread.status == .disconnected)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .scrollTargetLayout()
                .font(Theme.Typeface.reading)
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.vertical, 10)
            }
            // The transcript runs under the message box and fades toward the screen's foot.
            .fadesTowardFoot()
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        jumpToLatest(proxy)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 40, height: 40)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .riverPilotGlass(Circle(), interactive: true)
                    .padding(16)
                    .accessibilityLabel("Jump to the latest")
                    .accessibilityIdentifier("jump-to-latest")
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: atBottom)
            .scrollPosition(id: $visibleEntryID, anchor: .top)
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, geometry in
                keeper.scrolled(geometry, byUser: follower.state.userScrolling)
                let effect = follower.state.geometryChanged(from: old, to: geometry)
                syncAtBottom()
                if effect == .scrollToBottom { scrollDown(proxy) }
            }
            .onScrollPhaseChange { old, phase, context in
                if phase == .interacting { keeper.cancel() }
                let effect = follower.state.phaseChanged(from: old, to: phase, geometry: context.geometry)
                syncAtBottom()
                if effect == .scrollToBottom { scrollDown(proxy) }
                if phase == .idle { keeper.scrolled(context.geometry, byUser: true) }
            }
            .onChange(of: RowKeeper.Earlier(before: transcript.before, hidden: transcript.shown.startIndex)) { previous, now in
                guard now.prepends(after: previous), !follower.state.userScrolling, let (id, anchor) = keeper.inserted() else { return }
                proxy.scrollTo(id, anchor: anchor)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { keeper.forget(id) }
            }
            .onChange(of: visibleEntryID) { _, entryID in
                if selectedWork == nil, !atBottom, let entryID { store.setTranscriptAnchor(key, entryID: entryID) }
            }
            .onChange(of: atBottom) { _, bottom in
                if bottom { visibleEntryID = nil }
                if selectedWork == nil { store.setTranscriptAnchor(key, entryID: bottom ? nil : visibleEntryID) }
            }
            .onChange(of: transcript.scrollAnchor) { _, anchor in
                if selectedWork == nil, !atBottom, let anchor { visibleEntryID = anchor.entryID }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: [transcript.revision, queued.count]) { _, _ in
                reconcileFollowingWindow()
                scrollDown(proxy)
            }
            .onChange(of: pending.count) { _, _ in scrollDown(proxy, force: true) }
            .onChange(of: transcript.loaded) { _, loaded in
                if loaded {
                    proxy.scrollTo("bottom", anchor: .bottom)
                    acknowledge(thread: thread)
                }
            }
            .onChange(of: latestNotification) { _, _ in acknowledge(thread: thread) }
            .onChange(of: thread.unread) { _, unread in if unread { acknowledge(thread: thread) } }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
                acknowledge(thread: thread)
            }
            // The docked request and the message box float over the transcript, with no ground of their own.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if let dockedSelection {
                        let currentID = dockedSelection.current.id
                        let qDraft = questionDraft(for: currentID)
                        let qSession = qDraft.generation
                        DockedRequestPanel(
                            selection: dockedSelection,
                            hostId: key.host,
                            store: store,
                            written: questionDraftBinding(for: currentID).text(for: qSession),
                            composerFocused: composerFocused,
                            actionsDisabled: !transcript.loaded && !host.online,
                            onClearWritten: { clearQuestionDraftIfUnchanged(for: currentID, session: qSession, matchingTrimmed: $0) },
                            onCollapse: {
                                withAnimation(.snappy(duration: 0.22)) {
                                    store.editComposer(key).isDockedCollapsed = true
                                }
                            },
                            onExpand: {
                                composerFocused = false
                                withAnimation(.snappy(duration: 0.22)) {
                                    store.editComposer(key).isDockedCollapsed = false
                                }
                            },
                            onStep: { delta in
                                let nextID = DockedRequests.steppedID(from: dockedSelection, delta: delta)
                                withAnimation(.snappy(duration: 0.2)) {
                                    store.editComposer(key).selectedDockedRequestID = nextID
                                }
                            }
                        )
                        .id(currentID)
                    }
                    composer(host: host, thread: thread, docked: dockedSelection?.composerTarget)
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 6)
                .animation(.snappy(duration: 0.22), value: dockedSelection?.isCollapsed)
                .animation(.snappy(duration: 0.22), value: composerFocused)
            }
        }
    }

    /// The items of the shown work entries, by ID, for their summaries.
    /// Shown entries hold the newest items, so the search walks back from
    /// the end and stops once it has them all: a render costs what it
    /// shows, not what is loaded.
    private static func workItems(_ shown: ArraySlice<TranscriptEntry>, in items: [Item]) -> [String: Item] {
        var needed = Set<String>()
        for case .work(_, let ids, _) in shown { needed.formUnion(ids) }
        var found: [String: Item] = [:]
        for item in items.reversed() {
            if needed.isEmpty { break }
            if needed.remove(item.id) != nil { found[item.id] = item }
        }
        return found
    }

    private func state(_ thread: RiverPilotThread) -> FleetState {
        let items = host?.snapshot?.items ?? []
        let needsYou = items.contains { $0.threadId == thread.id && $0.isPendingRequest } || (host?.snapshot?.alerts[thread.id] ?? 0) > 0
        return FleetState(thread, needsYou: needsYou)
    }

    private func project(_ thread: RiverPilotThread) -> String? {
        guard let warp = thread.warp, let host else { return nil }
        return host.warps.first { $0.id == warp }?.name
    }

    private func canOfferModelPicker(host: HostState?, thread: RiverPilotThread) -> Bool {
        host?.snapshot?.capabilities?.modelSettings == true && host?.hasFullRow(thread.id) == true
    }

    private func canChooseModel(host: HostState?, thread: RiverPilotThread) -> Bool {
        host != nil && store.canSetModel(host: key.host, threadId: thread.id)
    }

    @ViewBuilder
    private func threadMenu(_ thread: RiverPilotThread) -> some View {
        Menu {
            Button(thread.unread ? "Mark as read" : "Mark as unread", systemImage: thread.unread ? "checkmark.circle" : "circle.fill") {
                Task { await store.act(host: key.host, .setUnread(threadId: key.thread, unread: !thread.unread)) }
            }
            if host?.snapshot?.capabilities?.documents == true {
                Button("Plans & Briefs", systemImage: "doc.text") {
                    model.push(.docs(key.host))
                }
            }
            if let url = pullRequest?.gitHubURL {
                Link(destination: url) { Label("Open pull request", systemImage: "arrow.triangle.pull") }
            }
            if thread.isRunning {
                Divider()
                Button("Force stop", systemImage: "xmark.octagon", role: .destructive) {
                    Task { await store.act(host: key.host, .killThread(threadId: key.thread)) }
                }
            }
        } label: {
            Label("Thread actions", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
        .accessibilityIdentifier("thread-menu")
    }

    private func syncAtBottom() {
        if atBottom != follower.state.atBottom {
            atBottom = follower.state.atBottom
        }
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) {
        follower.state.jumpToBottom()
        syncAtBottom()
        visibleEntryID = nil
        keeper.cancel()
        withAnimation(.snappy) { proxy.scrollTo("bottom", anchor: .bottom) }
    }

    /// Keeps the rendered transcript bounded to `TranscriptState.window` while
    /// following the bottom across sustained arrivals.
    private func reconcileFollowingWindow() {
        guard selectedWork == nil, follower.state.atBottom, !follower.state.userScrolling,
              store.transcript(key).shown.count > TranscriptState.window
        else { return }
        store.setTranscriptAnchor(key, entryID: nil)
    }

    private func scrollDown(_ proxy: ScrollViewProxy, force: Bool = false) {
        guard follower.state.atBottom || force else { return }
        if force { follower.pendingForce = true }
        guard !follower.scrollScheduled else { return }
        follower.scrollScheduled = true
        DispatchQueue.main.async {
            let forced = follower.pendingForce
            follower.scrollScheduled = false
            follower.pendingForce = false
            guard forced || (follower.state.atBottom && !follower.state.userScrolling) else { return }
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    private func acknowledge(thread: RiverPilotThread) {
        guard store.transcript(key).loaded, thread.unread else { return }
        Task { await store.act(host: key.host, .setUnread(threadId: key.thread, unread: false)) }
    }

    @ViewBuilder
    private func pendingRow(_ send: PendingSend, host: HostState) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            let waiting = store.isWaiting(send, in: key)
            UserBubble(
                text: send.item.text,
                note: send.error == nil && !waiting ? "Sending…" : nil,
                attachments: send.item.attachments ?? []
            )
                .padding(.top, Theme.Metrics.turnGap)
                .help(waiting ? "Waiting to send" : "")
            if send.error != nil {
                HStack(spacing: 14) {
                    Text("Not sent").fontWeight(.semibold).foregroundStyle(Theme.Palette.error)
                    Button("Retry") { store.retry(key, id: send.id) }
                        .disabled(send.command == nil && !(host.online || store.queuesSends(key)))
                        .accessibilityIdentifier("retry-send")
                    if send.command == nil {
                        Button("Restore") {
                            restoreDraft(send.item.text, attachments: send.item.attachments ?? [])
                            store.discardPending(key, id: send.id)
                        }
                        .disabled(!draft.isEmpty || uploading)
                    }
                    Button("Delete") { store.discardPending(key, id: send.id) }
                }
                .font(.footnote)
                .tint(Theme.Palette.accent)
            }
        }
    }

    private func sendMessage() {
        guard !uploading, let submission = draft.takeSubmission() else { return }
        composerFocused = false
        follower.state.jumpToBottom()
        syncAtBottom()
        visibleEntryID = nil
        keeper.cancel()
        store.send(
            host: key.host,
            threadId: key.thread,
            prompt: submission.prompt,
            attachments: submission.attachments
        )
    }

    private func clearQuestionDraftIfUnchanged(for requestID: String, session: Int, matchingTrimmed text: String) {
        guard store.composers[key]?.clearQuestionDraftIfUnchanged(for: requestID, session: session, matchingTrimmed: text) == true else { return }
        if activeComposerAnswerID == requestID {
            composerFocused = false
        }
    }

    private func restoreDraft(_ text: String, attachments: [Attachment] = []) {
        draft.restore(text, attachments: attachments)
        composerFocused = false
    }

    /// The composer expands on focus or when there's a draft. The input takes
    /// the full first row; the model picker and actions share the second.
    /// Send joins a running turn or answers the single docked question.
    @ViewBuilder
    private func composer(host: HostState, thread: RiverPilotThread, docked: Item?) -> some View {
        let question = docked?.singleQuestion
        // Only a single question redirects the message box. An approval can arrive mid-sentence.
        let answerID = question == nil ? nil : docked?.id
        let activeDraft = answerID.map { questionDraft(for: $0) } ?? draft
        let activeBinding = answerID.map { questionDraftBinding(for: $0) } ?? draftBinding
        let text = activeDraft.trimmedText
        let answering = answerID.map { store.composers[key]?.submission(for: $0).isSending == true } ?? false
        let canAttach = question == nil && host.snapshot?.capabilities?.attachments == true
        let hasContent = question == nil ? draft.hasSendableContent : !text.isEmpty
        let sendable = hasContent && !answering && !uploading && (host.online || store.queuesSends(key))
        let session = activeDraft.generation
        let fieldIdentity = "\(answerID ?? "message")-\(session)"
        let destination = Dictation.Destination(text: activeBinding.text(for: session)) {
            [store, key, questionID = question?.id] in
            guard let snapshot = store.host(key.host)?.snapshot else { return false }
            let pending = DockedRequests.pending(threadID: key.thread, snapshot: snapshot, shown: store.transcript(key).shown)
            let live = DockedRequests.resolve(
                pending: pending,
                selectedID: store.composers[key]?.selectedDockedRequestID,
                isCollapsed: store.composers[key]?.isDockedCollapsed ?? false
            )?.composerTarget
            guard let current = live?.singleQuestion else { return answerID == nil }
            return live?.id == answerID && current.id == questionID
        }
        let isExpanded = composerFocused || !text.isEmpty || (question == nil && !draft.attachments.isEmpty)
        let showsModelButton = isExpanded && question == nil && canOfferModelPicker(host: host, thread: thread)
        let cornerRadius: CGFloat = isExpanded ? 22 : 25

        VStack(alignment: .leading, spacing: 6) {
            ComposerAttachmentsStrip(
                attachments: draft.attachments,
                locked: uploading || question != nil,
                onRemove: { target in draft.attachments.removeAll { $0 == target } }
            )
            if question == nil, let attachStatus = store.composers[key]?.uploadError ?? (uploading ? "Attaching…" : nil) {
                Text(attachStatus)
                    .font(.footnote)
                    .foregroundStyle(store.composers[key]?.uploadError != nil ? Theme.Palette.error : Theme.Palette.muted)
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("attach-status")
            }
            modelChangeFeedback(showPendingLine: !showsModelButton)
            DictationBar(destination: destination, generation: session, requestID: answerID, expanded: isExpanded) {
                TextField(
                    question == nil ? "Message…" : "Or answer in your own words…",
                    text: activeBinding.text(for: session),
                    axis: .vertical
                )
                .lineLimit(1...5)
                .frame(maxWidth: .infinity, minHeight: isExpanded ? 24 : 40, alignment: .leading)
                .focused($composerFocused)
                .accessibilityIdentifier("composer")
                .id(fieldIdentity)
                .layoutValue(key: ComposerSlotKey.self, value: .input)

                if canAttach {
                    attachButton(host: host, expanded: isExpanded)
                        .layoutValue(key: ComposerSlotKey.self, value: .attach)
                }

                if showsModelButton {
                    modelButton(host: host, thread: thread)
                        .layoutValue(key: ComposerSlotKey.self, value: .model)
                }
            } stop: {
                if thread.isRunning { stopButton(expanded: isExpanded) }
            } submit: {
                sendButton(
                    docked: docked,
                    question: question,
                    session: session,
                    hasContent: hasContent,
                    sendable: sendable,
                    running: thread.isRunning,
                    expanded: isExpanded
                )
            }
            .id(key)
            .riverPilotGlass(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), interactive: true)
            .animation(.snappy(duration: 0.22), value: isExpanded)
        }
    }

    private func attachButton(host: HostState, expanded: Bool) -> some View {
        let size: CGFloat = expanded ? 36 : 40
        return Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") {
                attacher.pickingPhotos = true
            }
            Button("Choose Files…", systemImage: "doc") {
                attacher.pickingFiles = true
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(host.online && !uploading ? Color.primary : Theme.Palette.subtle)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .disabled(!host.online || uploading)
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("attach")
    }

    private func stopButton(expanded: Bool) -> some View {
        let size: CGFloat = expanded ? 34 : 40
        return Button {
            guard let request = stopAction.begin() else { return }
            Task {
                do {
                    try await store.performAction(host: key.host, .stop(threadId: key.thread))
                } catch {
                    if stopAction.fail(request, error: error) { store.resync(host: key.host) }
                }
            }
        } label: {
            Group {
                if stopAction.feedback == .pending || stopAction.feedback == .unknown {
                    ProgressView()
                } else {
                    Image(systemName: "stop.fill").font(.system(size: expanded ? 13 : 15, weight: .semibold))
                }
            }
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background {
                if expanded {
                    Circle().fill(Theme.Palette.surface)
                }
            }
            .overlay {
                if expanded {
                    Circle().stroke(Theme.Palette.border, lineWidth: 0.5)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!stopAction.feedback.canSubmit)
        .accessibilityLabel(stopAction.feedback.title("Stop", pending: "Stopping"))
        .accessibilityHint(stopAction.feedback.help)
        .accessibilityIdentifier("stop")
    }

    private func sendButton(
        docked: Item?,
        question: Question?,
        session: Int,
        hasContent: Bool,
        sendable: Bool,
        running: Bool,
        expanded: Bool
    ) -> some View {
        let size: CGFloat = expanded ? 34 : 40
        return Button {
            if let docked, let question {
                let current = questionDraft(for: docked.id).trimmedText
                guard !current.isEmpty else { return }
                answer(docked, question: question, session: session, text: current)
                return
            }
            sendMessage()
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: expanded ? 15 : 16, weight: .bold))
                .foregroundStyle(!hasContent ? Theme.Palette.subtle : Theme.Palette.page)
                .frame(width: size, height: size)
                .background(!hasContent ? Color.primary.opacity(0.07) : Theme.Palette.accent, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!sendable)
        .accessibilityIdentifier("send")
        .accessibilityLabel(question == nil ? "Send" : "Answer")
        .accessibilityHint(running ? "Joins the running turn" : "")
    }

    @ViewBuilder
    private func modelButton(host: HostState, thread: RiverPilotThread) -> some View {
        let changeState = store.modelChanges[key]
        let isPending: Bool = {
            switch changeState {
            case .saving, .unconfirmed: true
            case .refused, .none: false
            }
        }()
        let label = ModelSelectionPresentation.label(
            thread: thread,
            changeState: changeState
        )
        let enabled = canChooseModel(host: host, thread: thread)

        Button {
            composerFocused = false
            showingModelSheet = true
        } label: {
            HStack(spacing: 6) {
                if isPending {
                    ProgressView().controlSize(.mini)
                }
                Text(label)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(isPending || !enabled ? Theme.Palette.subtle : Theme.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityHint("Choose model and reasoning effort")
        .accessibilityIdentifier("composer-model")
    }

    @ViewBuilder
    private func modelChangeFeedback(showPendingLine: Bool) -> some View {
        switch store.modelChanges[key] {
        case .saving where showPendingLine:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Saving…")
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.muted)
            }
            .padding(.horizontal, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Saving…")
            .accessibilityIdentifier("model-change-status")
        case .unconfirmed where showPendingLine:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Refreshing…")
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.muted)
            }
            .padding(.horizontal, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Refreshing…")
            .accessibilityIdentifier("model-change-status")
        case .refused(_, let message):
            HStack(spacing: 6) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("model-change-error")
                Spacer(minLength: 0)
                Button {
                    store.clearModelChangeNotice(key)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.Palette.muted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss model error")
                .accessibilityIdentifier("dismiss-model-error")
            }
            .padding(.horizontal, 6)
        default:
            EmptyView()
        }
    }

    /// Answers the docked question with what its draft holds, and the option chosen, if any.
    private func answer(_ item: Item, question: Question, session: Int, text: String) {
        guard let token = store.editComposer(key).beginSubmission(for: item.id, submittedText: text) else { return }
        let answer = (store.composers[key]?.answers[item.id]?[question.id] ?? Answer()).written(text)
        Task {
            do {
                try await store.answer(host: key.host, threadId: item.threadId, id: item.id, answers: [question.id: answer])
                // Only what was sent for this request and session is cleared; newer text stays.
                clearQuestionDraftIfUnchanged(for: item.id, session: session, matchingTrimmed: text)
            } catch {
                store.error = "Answering a question failed: \(error.localizedDescription)"
                store.editComposer(key).failQuestionSubmission(for: item.id, token: token)
            }
        }
    }
}

extension Binding where Value == ComposerDraft {
    /// A `TextField` binding tied to one editing `session`. Once `ComposerDraft.clear()`
    /// or `restore(_:)` advances `generation`, reads return empty and late writes from
    /// the dismantled field are dropped.
    @MainActor
    func text(for session: Int) -> Binding<String> {
        Binding<String>(
            get: { wrappedValue.text(for: session) },
            set: { _ = wrappedValue.update($0, from: session) }
        )
    }
}

/// Keeps the row the user is reading where it is on screen when rows are
/// put above it, as "Load earlier" does; iOS 27's scroll view otherwise
/// stays at the content's top, and iOS 26's drifts. Rows report their frames in the scroll view's space,
/// whose 0 is the visible top. While the user scrolls, `reading` notes the
/// row at the screen's top and how far below the top it sits, a negative
/// distance inside a row taller than the screen. When rows are put above
/// the window, the row is scrolled to the anchor that puts it back, and
/// again while the rows above it settle from estimated to measured heights.
@MainActor
private final class RowKeeper {
    /// Changes exactly when rows are put above the window's top: a page
    /// fetched (`before`) or loaded rows revealed (`hidden`).
    struct Earlier: Equatable {
        let before: Int?
        let hidden: Int

        /// Rows went above the window's top, not out of it.
        func prepends(after previous: Earlier) -> Bool {
            if hidden < previous.hidden { return true }
            guard let older = previous.before, before != older else { return false }
            return before.map { $0 < older } ?? true
        }
    }

    private struct Row {
        let id: String
        let below: CGFloat
    }

    private var visibleHeight: CGFloat = 0
    private var frames: [String: CGRect] = [:]
    private var reading: Row?
    private var kept: Row?
    private var corrections = 0

    func scrolled(_ geometry: ScrollGeometry, byUser: Bool) {
        visibleHeight = geometry.containerSize.height
        guard byUser else { return }
        let covering = frames.first { $0.value.minY <= 0 && $0.value.maxY > 0 && abs($0.value.height - visibleHeight) >= 1 }
        let row = covering ?? frames.filter { $0.value.minY > 0 && $0.value.minY < visibleHeight }.min { $0.value.minY < $1.value.minY }
        reading = row.map { Row(id: $0.key, below: $0.value.minY) }
    }

    func inserted() -> (id: String, anchor: UnitPoint)? {
        guard let row = reading else { return nil }
        kept = row
        corrections = 0
        return (row.id, anchor(row, height: frames[row.id]?.height ?? 0))
    }

    func moved(_ id: String, to frame: CGRect) -> UnitPoint? {
        frames[id] = frame
        guard let row = kept, row.id == id, abs(frame.minY - row.below) > 0.5, corrections < 8 else { return nil }
        corrections += 1
        return anchor(row, height: frame.height)
    }

    /// The user moved the view, or sent and follows the newest row: nothing is put back.
    func cancel() {
        kept = nil
        reading = nil
    }

    func forget(_ id: String) {
        if kept?.id == id { kept = nil }
    }

    func gone(_ id: String) {
        frames[id] = nil
    }

    /// A row of height h at anchor y sits y × (visible height − h) below
    /// the visible top, which is above it for a row taller than the screen.
    /// No anchor places a row as tall as the screen, so `scrolled` keeps
    /// the row below one instead.
    private func anchor(_ row: Row, height: CGFloat) -> UnitPoint {
        let span = visibleHeight - height
        return UnitPoint(x: 0.5, y: abs(span) < 1 ? 0 : row.below / span)
    }
}

/// Tracks whether the transcript follows the newest message at the bottom.
///
/// Content or bottom-inset growth (streamed replies, composer or keyboard expansion,
/// docked cards) increases `contentSize.height` or `contentInsets.bottom` before
/// `scrollDown` runs. Only user scrolling (or an upward offset jump such as tapping
/// the status bar) unfollows the bottom; growth while following stays pinned and
/// asks the view to scroll to `"bottom"`.
struct BottomFollow: Equatable {
    static let tolerance: CGFloat = 24

    enum Effect: Equatable {
        case none
        case scrollToBottom
    }

    private(set) var atBottom = true
    private(set) var jumpingToBottom = false
    private(set) var userScrolling = false

    static func isNearBottom(_ geometry: ScrollGeometry) -> Bool {
        // What shows above the message box, not what runs under it.
        geometry.visibleRect.maxY - geometry.contentInsets.bottom >= geometry.contentSize.height - tolerance
    }

    /// The user tapped "Jump to the latest" or sent a message.
    mutating func jumpToBottom() {
        atBottom = true
        jumpingToBottom = true
        userScrolling = false
    }

    mutating func phaseChanged(from old: ScrollPhase, to phase: ScrollPhase, geometry: ScrollGeometry) -> Effect {
        let wasUser = old == .tracking || old == .interacting || old == .decelerating
        userScrolling = phase == .interacting || phase == .decelerating

        if phase == .tracking || phase == .interacting {
            jumpingToBottom = false
            if !Self.isNearBottom(geometry) {
                atBottom = false
            }
            return .none
        }

        if phase == .idle {
            let near = Self.isNearBottom(geometry)
            if jumpingToBottom {
                jumpingToBottom = false
                if near {
                    atBottom = true
                    return .none
                }
                // Layout changed (for example streaming or pinToNewest) mid-jump: finish the scroll.
                return .scrollToBottom
            }
            if near {
                atBottom = true
            } else if wasUser {
                atBottom = false
            }
        }

        return .none
    }

    mutating func geometryChanged(from old: ScrollGeometry, to new: ScrollGeometry) -> Effect {
        let near = Self.isNearBottom(new)
        if near {
            atBottom = true
            jumpingToBottom = false
            return .none
        }

        if userScrolling {
            atBottom = false
            jumpingToBottom = false
            return .none
        }

        if jumpingToBottom {
            return .none
        }

        // Not near bottom, not user-dragging, not jumping to bottom.
        // Distinguish an upward scroll (such as a status-bar tap) from content or
        // bottom-inset changes beneath a stationary viewport (including top-trimming
        // when pinToNewest drops older rows above).
        let contentHeightChanged = abs(new.contentSize.height - old.contentSize.height) > 0.5
        if new.contentOffset.y < old.contentOffset.y - 1 && new.contentSize.height >= old.contentSize.height - 0.5 {
            atBottom = false
            return .none
        }

        let layoutShifted =
            contentHeightChanged
            || new.contentInsets.bottom > old.contentInsets.bottom + 0.5
            || new.containerSize.height < old.containerSize.height - 0.5
        if atBottom && layoutShifted {
            return .scrollToBottom
        }

        return .none
    }
}

/// Non-observable holder for `BottomFollow` and scroll coalescing so per-frame
/// scroll-geometry updates never invalidate `ThreadView.body`.
@MainActor
private final class BottomFollowBox {
    var state = BottomFollow()
    var scrollScheduled = false
    var pendingForce = false
}

private struct WorkSelection: Identifiable {
    let id: String
    let itemIDs: [String]
}

struct UserBubble: View {
    let text: String
    var note: String?
    var attachments: [Attachment] = []

    var body: some View {
        VStack(alignment: .trailing, spacing: attachments.isEmpty ? 2 : 6) {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachments.isEmpty {
                MarkdownView(text: text, fills: false)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Theme.Palette.userBubble, in: Theme.bubble)
            }
            MessageAttachmentsView(attachments: attachments)
            if let note {
                Text(note).font(.caption).foregroundStyle(Theme.Palette.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
    }
}

/// An answer message: what the user chose, then the question it answers,
/// cut to two lines until tapped.
struct AnswerBubble: View {
    let answers: [AnsweredQuestion]
    @State var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Reply to question", systemImage: "arrowshape.turn.up.left")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(answers) { answer in
                VStack(alignment: .leading, spacing: 4) {
                    Text(answer.answer)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(answer.question)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.Palette.userBubble, in: Theme.bubble)
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(expanded ? "Shortens the question" : "Shows the whole question")
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
    }
}

struct MessageView: View {
    let item: Item
    let hostId: String
    let store: ThreadStore
    let fromTitle: String?
    let onOpenThread: (String) -> Void

    var body: some View {
        switch item.kind {
        case .user, .peer, .assistant:
            VStack(alignment: .leading, spacing: 4) {
                if let from = item.from {
                    Button {
                        onOpenThread(from)
                    } label: {
                        Text("From \(fromTitle ?? "unavailable thread")").font(.caption).foregroundStyle(.secondary)
                    }
                    .disabled(fromTitle == nil)
                }
                if item.kind == .assistant {
                    MarkdownView(text: item.text)
                        .accessibilityIdentifier("assistant-\(item.id)")
                } else if let answers = item.answers {
                    AnswerBubble(answers: answers)
                        .accessibilityIdentifier("answer-\(item.id)")
                } else if item.from != nil {
                    MarkdownView(text: item.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Theme.Palette.card, in: Theme.shape(Theme.Radius.bubble))
                        .overlay(Theme.shape(Theme.Radius.bubble).stroke(Theme.Palette.border, lineWidth: 0.5))
                } else if let page = item.message?.pageReply {
                    Text("From \(page.fileName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    UserBubble(text: page.text, attachments: item.attachments ?? [])
                } else {
                    UserBubble(text: item.text, attachments: item.attachments ?? [])
                }
            }
            .padding(.top, item.kind == .user ? Theme.Metrics.turnGap : 0)
        case .question:
            QuestionCard(item: item, hostId: hostId, store: store)
        case .approval:
            ApprovalCard(item: item, hostId: hostId, store: store)
        case .error:
            Label("This turn stopped with an error.", systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(Theme.Palette.error)
                .contextMenu {
                    Button("Copy the error", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                }
                .accessibilityIdentifier("error-\(item.id)")
        case .compaction:
            Text("Context compacted").font(.caption).foregroundStyle(.secondary)
        case .system, .reasoning, .tool:
            Text(item.text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// The thread's title, and under it its state and project as one quiet line.
/// The thread's pull request under the header: its number, then as many of
/// its pills (draft, checks, review, queue) as fit. A tap opens it on GitHub.
struct PullRequestStrip: View {
    let pr: DashboardPR
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if let url = pr.gitHubURL {
                Button { openURL(url) } label: { strip(chevron: true) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens it on GitHub")
            } else {
                strip(chevron: false)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(([pr.number.map { "Pull request \($0)" } ?? "Pull request"] + pr.badges.map(\.text)).joined(separator: ", "))
        .accessibilityIdentifier("thread-pr")
    }

    private func strip(chevron: Bool) -> some View {
        let badges = pr.badges
        return HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.pull")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(pr.stage.tint)
            Text(verbatim: pr.number.map { "#\($0)" } ?? "Pull request")
                .font(.subheadline.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                pills(badges[...])
                pills(badges.prefix(2))
                pills(badges.prefix(1))
                Color.clear.frame(width: 0, height: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.Palette.subtle)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
        .contentShape(Capsule())
    }

    private func pills(_ badges: ArraySlice<PullRequestBadge>) -> some View {
        HStack(spacing: 6) {
            ForEach(badges, id: \.self) { Pill(badge: $0) }
        }
        .fixedSize()
    }
}

struct ThreadTitle: View {
    let thread: RiverPilotThread
    let state: FleetState
    let project: String?
    var syncLabel: String?

    @MainActor
    static func syncLabel(store: ThreadStore, host: HostState?, key: ThreadKey) -> String? {
        if let host, host.error != nil { return "Sync error" }
        if host?.online != true { return nil }
        let transcript = store.transcript(key)
        if transcript.error != nil { return "Sync error" }
        if !store.isSynced(host: key.host) || host?.snapshot == nil { return "Resyncing…" }
        let transcriptCurrent = !store.isTranscriptLoading(key)
            && (transcript.loaded || host?.owns(key.thread) != true)
            && (host.map { transcript.generation >= $0.syncGeneration } ?? true)
        if !transcriptCurrent { return "Syncing…" }
        return nil
    }

    var body: some View {
        VStack(spacing: 1) {
            Text(thread.title.isEmpty ? "Untitled" : thread.title)
                .font(.headline)
                .lineLimit(1)
            HStack(spacing: 4) {
                StatusMark(mark: ThreadMark(status: thread.status, unread: false, needsYou: state == .needsYou, compacting: thread.compacting == true))
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                Text([word, project].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var word: String {
        if let syncLabel { return syncLabel }
        switch thread.status {
        case .failed: return "Stopped"
        case .disconnected: return "Disconnected"
        case .killed: return "Stopped"
        default:
            switch state {
            case .needsYou: return "Needs you"
            case .working: return "Working"
            case .finished: return "Finished"
            case .stopped: return "Stopped"
            case .quiet: return "Idle"
            }
        }
    }
}

/// A run of work as one line: what it did and how long it took. While it
/// runs, its newest step shows in place, with how long so far.
struct WorkLine: View {
    let summary: WorkSummary
    let live: Bool

    var body: some View {
        if live {
            TimelineView(.periodic(from: .now, by: 10)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusMark(mark: ThreadMark(status: .running, unread: false))
                        Text(summary.current?.verb ?? "Thinking").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        if let object = summary.current?.object, !object.isEmpty {
                            Text(object).font(Theme.Typeface.codeSmall).foregroundStyle(Theme.Palette.muted).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    if summary.started != nil {
                        HStack(spacing: 3) {
                            Text(summary.label(now: context.date))
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        }
                        .font(.caption)
                        .foregroundStyle(Theme.Palette.muted)
                        .padding(.leading, 24)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(Theme.shape(16).stroke(Theme.Palette.border, lineWidth: 1))
                .contentShape(Rectangle())
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "checkmark").font(.caption.weight(.semibold))
                Text(summary.label())
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .foregroundStyle(Theme.Palette.muted)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
    }
}

/// Says the thread stopped before it finished, and what picks it up again.
struct StoppedBanner: View {
    let disconnected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusMark(mark: ThreadMark(status: .failed, unread: false)).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(disconnected ? "This thread lost its connection" : "This thread stopped before it finished")
                    .font(.subheadline.weight(.semibold))
                Text("Send a message to pick up where it left off.")
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Theme.Palette.error.opacity(0.09), in: Theme.shape(16))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("stopped-banner")
    }
}
