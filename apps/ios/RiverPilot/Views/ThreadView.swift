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
    @AppStorage(ReadingSize.key) private var readingSize = ReadingSize.standard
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
    /// The find bar, while it is open.
    @State private var find: FindState?
    @FocusState private var findFocused: Bool
    @State private var actions = ThreadActions()
    /// How the thread notifies: the ⋯ menu shows and sets it.
    @State private var notify = ThreadNotify.standard
    /// The plan the thread is working through, as last listed and read.
    @State private var activePlan: ActivePlan?
    /// The plan whose strip the user put away for this thread.
    @State private var openedPullRequest: HostedPR?
    @State private var clipboard = ClipboardImages()
    /// The reply that was newest when the user last read the conversation's foot.
    @State private var replySeen: String?
    @Environment(\.dismiss) private var dismiss
    /// Shown beside the list on a wide screen: there is nothing to go back to.
    @Environment(\.inSplitDetail) private var inSplitDetail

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

    private var pullRequests: [HostedPR] {
        model.dashboard.pullRequests(store: store).filter { $0.threadKey == key && $0.pr.state.lowercased() == "open" }
    }

    // In parts: as one chain of modifiers, Xcode 26 gives up type-checking it.
    var body: some View {
        lived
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

    private var page: some View {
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
        .background(Theme.Palette.canvas)
        // The bar has no fill of its own: the transcript scrolls under it and fades out there.
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationTitle(thread?.title ?? fallbackTitle ?? "Thread")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(inSplitDetail)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let thread {
                    let label = ThreadTitle.syncLabel(store: store, host: host, key: key)
                    ThreadTitle(
                        thread: thread, project: project(thread), family: familyQuery(thread), snapshot: host?.snapshot,
                        silentAt: store.silentAt[key.host], online: host?.online == true,
                        connection: ThreadIndicators.connectionLabel(store: store, host: key.host),
                        computer: ThreadHostAvailability.cleanHostDisplayName(host?.name), syncLabel: label,
                        offlineCached: host?.online != true && host?.error == nil && !store.transcript(key).items.isEmpty,
                        hubCopy: store.transcript(key).hubCopy)
                        .id(key)
                        // The bar sizes a title by its ideal width, so ask for all there is.
                        .frame(minWidth: 0, idealWidth: 500, maxWidth: .infinity, alignment: .leading)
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
                if thread != nil {
                    Button("Find in thread", systemImage: "magnifyingglass") {
                        if find == nil { find = FindState() } else { closeFind() }
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("find-in-thread")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let thread { threadMenu(thread) }
            }
        }
    }

    private var watched: some View {
        page
        .sheet(item: $openedPullRequest) { opened in
            PullRequestDetailSheet(model: model, opened: opened).reportsScreen(.pullRequest, to: model)
        }
        .onChange(of: notify) { _, choice in
            guard choice != ThreadNotify.of(key, in: model.defaults) else { return }
            ThreadNotify.set(choice, for: key, in: model.defaults)
            (UIApplication.shared.delegate as? AppDelegate)?.notifier.preferencesChanged()
        }
        // The thread's plans are listed when it opens and when a turn starts or ends.
        .task(id: PlanWatch(online: host?.online == true, running: thread?.isRunning == true)) { await readPlan(listing: true) }
        // While it works, the plan is read again as work arrives: a step at a time, not a message.
        .task(id: store.transcript(key).entries.count / 12) {
            if thread?.isRunning == true, activePlan != nil { await readPlan(listing: false) }
        }
        .watching(clipboard)
        .modifier(ThreadActionDialogs(model: model, key: key, title: thread?.title ?? "", actions: $actions, place: place))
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
    }

    private var lived: some View {
        watched
        .sheet(isPresented: $showingModelSheet) {
            if let thread {
                ModelSheet(store: store, key: key, thread: thread)
                    .presentationBackground(Theme.Palette.page)
            }
        }
        .onAppear {
            voice.onStart = { [usage = model.usage] in usage.track(.dictationStarted) }
            seedFixtureDraft()
            if !atBottom { store.setTranscriptAnchor(key, entryID: visibleEntryID) }
            store.ensureTranscript(key)
            notify = ThreadNotify.of(key, in: model.defaults)
        }
        .onChange(of: host?.syncGeneration) { _, _ in
            store.ensureTranscript(key)
            stopAction.reconcile(effectConfirmed: thread?.isRunning != true)
        }
        // Back, by button or swipe, puts the keyboard away as the page starts to leave.
        .background(leavingWatch)
        .onDisappear {
            store.composers[key]?.uploadError = nil
            store.releaseTranscript(key)
        }
        .environment(voice)
        .environment(\.attachmentSource, AttachmentSource(store: store, host: key.host, cwd: thread?.cwd))
        // Sheets can cover the controls without making the thread disappear.
        .onChange(of: selectedWork != nil || showingModelSheet || attacher.pickingFiles || attacher.pickingPhotos) { voice.interrupt() }
        .onChange(of: model.offeredLink != nil || model.showingOffline || model.showingAddComputer) { voice.interrupt() }
    }

    @ViewBuilder
    private func conversation(host: HostState, snapshot: Snapshot, thread: RiverPilotThread) -> some View {
        let transcript = store.transcript(key)
        let queued = snapshot.queued.filter { $0.threadId == key.thread && $0.isOwnPrompt }
        let steering = queued.filter(\.isSteering)
        let queueControl = store.queueControl(key)
        let afterTurn = queued.filter { !$0.isSteering && !queueControl.deleting.contains($0.id) }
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
        let replyStart = Self.latestReplyStart(entries)
        let byId = Self.workItems(entries, in: transcript.items)
        let working = thread.isRunning && dockedSelection == nil && !entries.contains { entry in
            if case .work(_, _, let running) = entry { return running }
            if case .item(let item) = entry { return item.isPendingRequest }
            return false
        }
        let summaries: Set<String> =
            transcript.loaded ? [] : Set(transcript.items.filter { $0.kind == .tool && $0.tool == nil }.map(\.id))
        let conclusions = Self.conclusions(entries)
        let turnTotals = TurnTotals.footers(entries: entries, work: byId, running: thread.isRunning)
        let references = ReferenceContext(model: model, key: key, cwd: thread.cwd)
        let latestNotification = entries.last { entry in
            if case .item(let item) = entry { return item.notification == true }
            return false
        }?.id

        if find != nil {
            FindBar(find: Binding(get: { find ?? FindState() }, set: { if find != nil { find = $0 } }), focused: $findFocused, onDone: closeFind)
                .transition(.move(edge: .top).combined(with: .opacity))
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
                            VStack(alignment: .leading, spacing: 6) {
                                MessageView(
                                    item: item, hostId: key.host, store: store, fromTitle: item.from.flatMap { titles[$0] },
                                    concludes: conclusions.contains(item.id),
                                    onOpenThread: { model.open(host: key.host, thread: $0) })
                                    .disabled(item.isPendingRequest && !transcript.loaded && !host.online)
                                // What the turn this reply ends took.
                                if let totals = turnTotals[entry.id] { TurnFooter(totals: totals) }
                            }
                            .id(item.id)
                        case .work(let id, let itemIDs, let running):
                            // Opens in place; skipped while its items are unchanged, so a
                            // streaming reply does not draw every run of work again.
                            WorkEntryRow(
                                model: model, key: key, id: id, items: itemIDs.compactMap { byId[$0] },
                                live: running && thread.isRunning,
                                disabled: itemIDs.contains(where: summaries.contains), cwd: thread.cwd,
                                onShowAll: {
                                    store.setTranscriptAnchor(key, entryID: entry.id)
                                    selectedWork = WorkSelection(id: id, itemIDs: itemIDs)
                                })
                                .equatable()
                                .id(entry.id)
                        }
                        }
                        .background {
                            Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { frame in
                                if let anchor = keeper.moved(entry.id, to: frame) { proxy.scrollTo(entry.id, anchor: anchor) }
                            }
                        }
                        // The message found: a bar in the margin beside it, and its words marked.
                        .overlay(alignment: .leading) {
                            if find?.current == entry.id {
                                Capsule().fill(Theme.Palette.warning).frame(width: 3).offset(x: -10)
                                    .accessibilityIdentifier("find-match")
                            }
                        }
                        .environment(\.findQuery, find?.current == entry.id ? find?.answered : nil)
                        .environment(\.referenceContext, references)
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
                    ForEach(outboxed) { send in
                        pendingRow(send, host: host)
                    }
                    if thread.status == .failed || thread.status == .disconnected {
                        StoppedBanner(disconnected: thread.status == .disconnected)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .scrollTargetLayout()
                .font(ReadingSize.font(readingSize))
                .padding(.horizontal, Theme.Metrics.reading)
                .padding(.vertical, 10)
            }
            // The transcript runs under the message box and fades toward the screen's foot. At its head it
            // runs under the bar, which has no fill: the system's soft edge blurs it there.
            // The transcript runs under the message box and fades toward the screen's foot, and runs under
            // the bar and fades out behind it. The fade is the thread's own, so the system's edge is off.
            .fadesTowardHeadAndFoot()
            .noSystemTopScrollEdge()
            // Opens at the latest message from its first frame, so the bar's soft edge is there at once
            // and does not wait for the scroll to the foot.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    JumpControls(
                        showsNewReply: replyStart != nil && replyStart != replySeen,
                        toNewReply: { if let replyStart { jumpToReply(replyStart, proxy) } },
                        toLatest: { jumpToLatest(proxy) })
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .overlay(alignment: .trailing) {
                TurnScrubber(
                    source: TurnScrubber.Source(count: transcript.entries.count, first: transcript.entries.first?.id),
                    entries: { [store, key] in store.transcript(key).entries },
                    onScrub: { scrub(to: $0, proxy) })
                    .equatable()
            }
            .environment(\.quoteInChat, QuoteAction { text, source in quote(text, from: source) })
            .onChange(of: replyStart) { _, start in if atBottom { replySeen = start } }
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
                if bottom { visibleEntryID = nil; replySeen = replyStart }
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
            .onChange(of: find?.target) { _, target in
                if let target { show(match: target.entry, proxy) }
            }
            // Every loaded message is searched, off the main thread, once typing pauses and when one arrives.
            .task(id: FindRequest(query: find?.query, entries: transcript.entries.count)) {
                guard let query = find?.query else { return }
                let entries = transcript.entries
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                let found = await Task.detached { ThreadFind.matches(query, in: entries) }.value
                guard !Task.isCancelled, find?.query == query else { return }
                find?.take(found, for: query)
            }
            .onChange(of: latestNotification) { _, _ in acknowledge(thread: thread) }
            .onChange(of: thread.unread) { _, unread in if unread { acknowledge(thread: thread) } }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
                acknowledge(thread: thread)
                replySeen = replyStart
            }
            // The thread's plan and pull request float over the top of the transcript, which scrolls under them.
            .safeAreaInset(edge: .top, spacing: 0) { chipsRow }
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
                    ForEach(afterTurn) { message in
                        QueuedPill(
                            message: message, control: queueControl,
                            canEdit: queueControl.editing == nil && draft.isEmpty && !uploading && dockedSelection == nil,
                            online: host.online,
                            sendNow: { store.sendQueuedNow(key, id: message.id) },
                            edit: {
                                store.beginQueuedEdit(key, message: message)
                                composerFocused = true
                            },
                            delete: { store.deleteQueued(key, id: message.id) },
                            release: { store.releaseQueuedEdit(key, id: message.id) })
                    }
                    if let notice = queueControl.notice {
                        QueueNotice(text: notice) { store.dismissQueueNotice(key) }
                    }
                    if queueControl.editing != nil {
                        QueuedEditBar(saving: queueControl.saving) { store.cancelQueuedEdit(key) }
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

    /// Where the newest reply starts: the first entry after the user's last
    /// message. `nil` when nothing follows it. It walks back from the end, and so stops within the last turn.
    private static func latestReplyStart(_ shown: ArraySlice<TranscriptEntry>) -> String? {
        var start: String?
        for entry in shown.reversed() {
            if case .item(let item) = entry, item.kind == .user, item.from == nil { break }
            start = entry.id
        }
        return start
    }

    /// The replies that end a run of work, which a hairline sets off from it.
    private static func conclusions(_ shown: ArraySlice<TranscriptEntry>) -> Set<String> {
        var found: Set<String> = []
        var afterWork = false
        for entry in shown {
            if case .work = entry { afterWork = true; continue }
            if afterWork, case .item(let item) = entry, item.kind == .assistant { found.insert(item.id) }
            afterWork = false
        }
        return found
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

    /// Only idle and delegating threads can show a descendant's state. Use
    /// the sidebar's resolved tree, including reviewers on other computers.
    private func familyQuery(_ thread: RiverPilotThread) -> ThreadFamilyQuery? {
        guard thread.status == .idle || thread.status == .delegating else { return nil }
        return ThreadFamilyQuery(
            key: key, hosts: store.hosts, orderingHost: model.isUnifiedSidebar ? nil : model.orderingHost,
            preferredOrderingHost: model.unifiedOrderingHost, liveHosts: ThreadIndicators.liveHosts(store))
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

    private func threadMenu(_ thread: RiverPilotThread) -> some View {
        let transcript = store.transcript(key)
        let earlier: EarlierHistory =
            transcript.hidesEarlier ? .hidden : transcript.before == nil ? .none : transcript.loading ? .loading : .onComputer
        return ThreadMenu(
            model: model, key: key, thread: thread,
            pullRequest: pullRequests.max { ($0.pr.lastCheckedAt ?? "") < ($1.pr.lastCheckedAt ?? "") }?.pr.gitHubURL, earlier: earlier,
            notify: notify, chooseNotify: { notify = $0 }, actions: $actions, place: place)
            .equatable()
    }

    /// Moves the thread. A retired thread has no conversation left to show, so this leaves it.
    private func place(_ edit: PlacementEdit) {
        Task {
            do {
                try await store.applyPlacement(edit)
                if edit.to == .retired { dismiss() }
            } catch {
                actions.failure = PlacementEdit.failure(error)
            }
        }
    }

    /// A UI test's draft with media in it. Its own function: inside the body's chain of modifiers
    /// it cost the type checker more than an older compiler allows.
    private func seedFixtureDraft() {
        #if DEBUG && targetEnvironment(simulator)
            let asked: Bool = CommandLine.arguments.contains("-dictation-media-draft")
            let current: ComposerDraft = draft
            let untouched: Bool = current.isEmpty && current.generation == 0
            guard asked, untouched else { return }
            let movie = Attachment(path: "/fixtures/movie.mp4", name: "movie.mp4", mediaType: "video/mp4")
            let photo = Attachment(path: "/fixtures/photo.png", name: "photo.png", mediaType: "image/png")
            draft = ComposerDraft(text: "typed", attachments: [movie, photo])
        #endif
    }

    private var leavingWatch: some View {
        LeavingPage {
            composerFocused = false
            findFocused = false
        }
    }

    @ViewBuilder private var chipsRow: some View {
        let prs = pullRequests
        if find == nil, activePlan != nil || !prs.isEmpty {
            ThreadChips(
                plan: activePlan, pullRequests: prs, model: model, openPlan: openPlan,
                openPullRequest: { openedPullRequest = $0 })
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                .padding(.horizontal, Theme.Metrics.reading)
                .padding(.vertical, 2)
        }
    }

    private func openPlan() {
        guard let activePlan else { return }
        model.push(.plan(hostId: key.host, id: activePlan.id))
    }

    /// Finds the thread's plan among the ones its computer lists, and reads
    /// it for the step in hand. Offline, what was listed before still shows.
    private func readPlan(listing: Bool) async {
        let documents = model.documents
        let canAsk = host?.online == true && host?.snapshot?.capabilities?.documents == true
            && store.connectionState(for: key.host) == .open
        if listing, canAsk { await documents.refresh(store: store) }
        guard !Task.isCancelled else { return }
        var plan = ActivePlan.of(thread: key.thread, among: documents.plans(hosts: [key.host]).map(\.doc))
        if let listed = plan {
            let ref = DocRef(host: key.host, id: listed.id)
            let detail = canAsk ? (try? await documents.readPlan(ref, store: store)) ?? documents.planDetail(ref) : documents.planDetail(ref)
            guard !Task.isCancelled else { return }
            if let detail { plan = listed.read(detail) }
        }
        if activePlan != plan { activePlan = plan }
    }

    private func closeFind() {
        findFocused = false
        find = nil
    }

    /// Brings a found message into view, and stops following the newest while it is read.
    private func show(match id: String, _ proxy: ScrollViewProxy) {
        keeper.cancel()
        follower.state.leaveBottom()
        // The window widens to hold the anchored entry, where it lies above what is shown.
        visibleEntryID = id
        store.setTranscriptAnchor(key, entryID: id)
        syncAtBottom()
        DispatchQueue.main.async {
            withAnimation(.snappy(duration: 0.2)) {
                proxy.scrollTo(id, anchor: .center)
                // Within a long message, to the block that holds the text.
                proxy.scrollTo(FindMark.anchor, anchor: .center)
            }
        }
    }

    /// Goes to one of the user's turns as the scrubber passes it: at once, and no longer following the newest.
    private func scrub(to id: String, _ proxy: ScrollViewProxy) {
        keeper.cancel()
        follower.state.leaveBottom()
        visibleEntryID = id
        store.setTranscriptAnchor(key, entryID: id)
        syncAtBottom()
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .top) }
    }

    /// Scrolls to where the newest reply starts, to read it from its first line.
    private func jumpToReply(_ id: String, _ proxy: ScrollViewProxy) {
        replySeen = id
        keeper.cancel()
        follower.state.leaveBottom()
        visibleEntryID = id
        store.setTranscriptAnchor(key, entryID: id)
        syncAtBottom()
        DispatchQueue.main.async {
            withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: .top) }
        }
    }

    /// Adds a passage to the message box as a quote, after what it holds, ready to reply under.
    private func quote(_ text: String, from source: String?) {
        guard thread != nil else { return }
        QuoteRequest(key: key, text: text, source: source).prefill(store)
        composerFocused = true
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
        guard store.transcript(key).loaded, thread.unread, !actions.keptUnread else { return }
        Task { await store.act(host: key.host, .setUnread(threadId: key.thread, unread: false)) }
    }

    @ViewBuilder
    private func pendingRow(_ send: PendingSend, host: HostState) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            let waiting = store.isWaiting(send, in: key)
            // A message kept for a computer that is away says what it waits for.
            let away = waiting && (!host.online || store.connectionState(for: key.host) != .open)
            UserBubble(
                text: send.item.text,
                note: send.error != nil
                    ? nil
                    : away ? "Queued — sends when connected"
                    : waiting ? nil
                    : send.delivery == .afterTurn ? "Queuing after this turn…" : "Sending…",
                attachments: send.item.attachments ?? []
            )
                .padding(.top, Theme.Metrics.turnGap)
                .help(waiting ? "Waiting to send" : "")
                .accessibilityIdentifier("pending-\(send.id)")
            if let reason = send.error {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(Theme.Palette.muted)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(3)
                    .padding(.leading, 56)
                    .accessibilityIdentifier("send-failure-\(send.id)")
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
                        .accessibilityIdentifier("restore-send")
                    }
                    Button("Delete") { store.discardPending(key, id: send.id) }
                        .accessibilityIdentifier("delete-send")
                }
                .font(.footnote)
                .tint(Theme.Palette.accent)
            }
        }
    }

    private func sendMessage(_ delivery: SendDelivery = .steer) {
        guard !uploading else { return }
        // The box holds a queued message's text: Send saves it over that message.
        if store.queueControl(key).editing != nil {
            if store.saveQueuedEdit(key) != nil { composerFocused = false }
            return
        }
        guard let submission = draft.takeSubmission() else { return }
        composerFocused = false
        follower.state.jumpToBottom()
        syncAtBottom()
        visibleEntryID = nil
        keeper.cancel()
        store.send(
            host: key.host,
            threadId: key.thread,
            prompt: submission.prompt,
            attachments: submission.attachments,
            delivery: delivery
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

    /// The message box: the input takes the full first row; attach, the model
    /// and the actions share the second. Send joins a running turn or answers
    /// the single docked question.
    @ViewBuilder
    private func composer(host: HostState, thread: RiverPilotThread, docked: Item?) -> some View {
        // While the box holds a queued message's text it answers nothing: Send saves the edit.
        let question = store.queueControl(key).editing == nil ? docked?.singleQuestion : nil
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
        let showsModelButton = question == nil && canOfferModelPicker(host: host, thread: thread)
        let shape = Theme.shape(Theme.Radius.composer)
        let editingQueued = question == nil && store.queueControl(key).editing != nil
        // Holding Send offers to wait for the turn, where the computer can.
        let queues = question == nil && !editingQueued && thread.isRunning && store.canQueueAfterTurn(key)
        let placeholder = question != nil
            ? "Or answer in your own words…"
            : editingQueued ? "Edit the queued message…"
            : queues ? "Steer this turn, or hold Send to queue…"
            : thread.isRunning ? "Steer this turn…" : "Message thread…"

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
            DictationBar(destination: destination, generation: session, requestID: answerID) {
                TextField(
                    placeholder,
                    text: activeBinding.text(for: session),
                    axis: .vertical
                )
                .lineLimit(1...5)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .focused($composerFocused)
                .accessibilityIdentifier("composer")
                .id(fieldIdentity)
                .layoutValue(key: ComposerSlotKey.self, value: .input)

                if canAttach {
                    attachButton(host: host)
                        .layoutValue(key: ComposerSlotKey.self, value: .attach)
                }

                if showsModelButton {
                    modelButton(host: host, thread: thread)
                        .layoutValue(key: ComposerSlotKey.self, value: .model)
                }
            } stop: {
                if thread.isRunning { stopButton }
            } submit: {
                sendButton(
                    docked: docked,
                    question: question,
                    session: session,
                    hasContent: hasContent,
                    sendable: sendable && store.queueControl(key).saving == false,
                    running: thread.isRunning,
                    queues: queues,
                    saves: editingQueued
                )
            }
            .id(key)
            .background(Theme.Palette.panel, in: shape)
            .overlay(shape.stroke(Theme.Palette.border, lineWidth: 1).allowsHitTesting(false))
        }
    }

    private func attachButton(host: HostState) -> some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") {
                attacher.pickingPhotos = true
            }
            .accessibilityIdentifier("attach-photos")
            Button("Choose Files…", systemImage: "doc") {
                attacher.pickingFiles = true
            }
            .accessibilityIdentifier("attach-files")
            if clipboard.available {
                Button("Paste", systemImage: "doc.on.clipboard") {
                    attacher.uploadPasted(host: key.host, store: store, session: store.editComposer(key))
                }
                .accessibilityIdentifier("attach-paste")
            }
        } label: {
            ComposerCircle(fill: Theme.Palette.inset) {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(host.online && !uploading ? Color.primary : Theme.Palette.subtle)
            }
        }
        .disabled(!host.online || uploading)
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("attach")
    }

    private var stopButton: some View {
        Button {
            guard let request = stopAction.begin() else { return }
            Task {
                do {
                    try await store.performAction(host: key.host, .stop(threadId: key.thread))
                } catch {
                    if stopAction.fail(request, error: error) { store.resync(host: key.host) }
                }
            }
        } label: {
            ComposerCircle(fill: Theme.Palette.error.opacity(0.14)) {
                if stopAction.feedback == .pending || stopAction.feedback == .unknown {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "stop.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.Palette.error)
                }
            }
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
        queues: Bool,
        saves: Bool
    ) -> some View {
        let submit = {
            if let docked, let question {
                let current = questionDraft(for: docked.id).trimmedText
                guard !current.isEmpty else { return }
                answer(docked, question: question, session: session, text: current)
                return
            }
            sendMessage()
        }
        let label = ComposerCircle(fill: hasContent ? Theme.Palette.accent : Theme.Palette.inset) {
            Image(systemName: saves ? "checkmark" : "arrow.up")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(hasContent ? Theme.Palette.canvas : Theme.Palette.subtle)
        }
        return Group {
            if queues {
                // A tap steers, as ever; holding it offers to wait for the turn.
                Menu {
                    Button("Send after current turn", systemImage: "clock") { sendMessage(.afterTurn) }
                        .accessibilityIdentifier("send-after-turn")
                    Button("Steer now", systemImage: "arrow.up") { sendMessage(.steer) }
                        .accessibilityIdentifier("send-steer-now")
                } label: {
                    label
                } primaryAction: {
                    submit()
                }
                .menuOrder(.fixed)
                .buttonStyle(.plain)
            } else {
                Button(action: submit) { label }
                    .buttonStyle(.plain)
            }
        }
        .disabled(!sendable)
        .accessibilityIdentifier("send")
        .accessibilityLabel(question != nil ? "Answer" : saves ? "Save queued message" : "Send")
        .accessibilityHint(queues ? "Joins the running turn. Hold to send after the turn instead." : running ? "Joins the running turn" : "")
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
            HStack(spacing: 4) {
                if isPending {
                    ProgressView().controlSize(.mini)
                }
                Text(label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if enabled { Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold)) }
            }
            .foregroundStyle(Theme.Palette.subtle)
            .padding(.horizontal, 4)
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

    /// The view went to a message of its own choosing, as a found one: what arrives
    /// below no longer pulls it down.
    mutating func leaveBottom() {
        atBottom = false
        jumpingToBottom = false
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

/// When the thread's plans are listed again.
private struct PlanWatch: Equatable {
    let online: Bool
    let running: Bool
}

/// What a search of the thread answers: the text typed, over the messages loaded.
private struct FindRequest: Equatable {
    let query: String?
    let entries: Int
}

private struct WorkSelection: Identifiable {
    let id: String
    let itemIDs: [String]
}

/// One of the message box's round controls: a small disc in a target a finger can hit.
struct ComposerCircle<Content: View>: View {
    let fill: Color
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: 30, height: 30)
            .background(fill, in: Circle())
            .frame(width: 36, height: 40)
            .contentShape(Rectangle())
    }
}

/// The user's message, and under it when it was sent or what it waits for.
struct UserBubble: View {
    let text: String
    var note: String?
    var attachments: [Attachment] = []

    var body: some View {
        VStack(alignment: .trailing, spacing: attachments.isEmpty ? 4 : 6) {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachments.isEmpty {
                MarkdownView(text: text, fills: false)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Theme.Palette.userBubble, in: Theme.bubble)
            }
            MessageAttachmentsView(attachments: attachments, text: text)
            if let note {
                Text(note).font(.caption.monospacedDigit()).foregroundStyle(Theme.Palette.subtle)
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
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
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
    /// It ends a run of work: a hairline parts them.
    var concludes = false
    let onOpenThread: (String) -> Void

    private var sent: String? { item.kind == .user ? item.date.map { Theme.sentTime($0) } : nil }

    var body: some View {
        switch item.kind {
        case .user, .peer, .assistant:
            VStack(alignment: .leading, spacing: 4) {
                if let from = item.from, item.kind == .assistant || item.answers != nil {
                    Button {
                        onOpenThread(from)
                    } label: {
                        Text("From \(fromTitle ?? "unavailable thread")").font(.caption).foregroundStyle(.secondary)
                    }
                    .disabled(fromTitle == nil)
                }
                if item.kind == .assistant {
                    if concludes {
                        Rectangle().fill(Theme.Palette.border).frame(height: 1).padding(.bottom, 10)
                    }
                    MarkdownView(text: item.text)
                        // A long press is the message's menu; a code block keeps its own selection.
                        .textSelection(.disabled)
                        .contentShape(Rectangle())
                        .modifier(MessageQuoteMenu(text: item.text, source: "Assistant", id: item.id))
                        .accessibilityIdentifier("assistant-\(item.id)")
                    MessageAttachmentsView(attachments: item.attachments ?? [], text: item.text, received: true)
                } else if let answers = item.answers {
                    AnswerBubble(answers: answers)
                        .accessibilityIdentifier("answer-\(item.id)")
                } else if item.from != nil {
                    PeerMessageCard(item: item, fromTitle: fromTitle, onOpenThread: onOpenThread)
                        .textSelection(.disabled)
                        .modifier(MessageQuoteMenu(text: item.text, source: fromTitle ?? "Another thread", id: item.id))
                } else if let page = item.message?.pageReply {
                    Text("From \(page.fileName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    UserBubble(text: page.text, note: sent, attachments: item.attachments ?? [])
                        .textSelection(.disabled)
                        .modifier(MessageQuoteMenu(text: page.text, source: "Your message", id: item.id))
                } else {
                    UserBubble(text: item.text, note: sent, attachments: item.attachments ?? [])
                        .textSelection(.disabled)
                        .modifier(MessageQuoteMenu(text: item.text, source: "Your message", id: item.id))
                }
            }
            .environment(\.pictureStreaming, item.state == .running)
            .padding(.top, item.kind == .user ? Theme.Metrics.turnGap : 0)
        case .question:
            QuestionCard(item: item, hostId: hostId, store: store)
        case .approval:
            ApprovalCard(item: item, hostId: hostId, store: store)
        case .error:
            NoticeCard(item: item)
        case .compaction:
            Text("Context compacted").font(.caption).foregroundStyle(.secondary)
        case .system where !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            NoticeCard(item: item)
        case .system, .reasoning, .tool:
            Text(item.text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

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

/// The thread's title, and under it its mark, warp and computer as one quiet
/// line. The line says the state in words only when it is not the usual one.
struct ThreadTitle: View {
    let thread: RiverPilotThread
    let project: String?
    var family: ThreadFamilyQuery?
    @State private var childWork: ChildWork?
    var snapshot: Snapshot?
    var silentAt: Date?
    var online = true
    var connection: String?
    var computer: String?
    var syncLabel: String?
    /// The computer is away and what shows is the transcript kept on the phone.
    var offlineCached = false
    /// That transcript is the copy another computer keeps, which may be behind.
    var hubCopy = false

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
        AtDeadline(date: silentAt) { silent in
            title(ThreadIndicators(thread: thread, row: nil, snapshot: snapshot, silent: silent, connection: connection, children: childWork))
        }
        .task(id: family) {
            guard let family else { childWork = nil; return }
            let work = await Task.detached { family.resolve() }.value
            if !Task.isCancelled { childWork = work }
        }
    }

    private func title(_ status: ThreadIndicators) -> some View {
        let place = [project, computer].compactMap { $0 }
        let said = syncLabel ?? status.label
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(thread.title.isEmpty ? "Untitled" : thread.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                ThreadFlags(thread: thread)
                if status.requests > 0 { NeedsBadge(count: status.requests) }
            }
            HStack(spacing: 4) {
                StatusMark(mark: status.mark, spins: true, inHeader: true)
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                if let computer {
                    HostGlyph.thread(computer, online: online, syncing: syncLabel != nil)
                }
                Text(offlineCached ? "\(computer ?? "Computer") offline · \(hubCopy ? "synced copy, may be behind" : "cached")" : ([said] + place).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            ([status.accessibilityLabel, offlineCached ? (hubCopy ? "Offline, showing another computer's copy, which may be behind" : "Offline, showing the saved copy") : syncLabel].compactMap { $0 } + place)
                .joined(separator: ", "))
    }
}

/// A run of work as one quiet card: what it did and how long it took. While
/// it runs, its newest step shows in place, with how long so far.
struct WorkLine: View {
    let summary: WorkSummary
    let live: Bool

    var body: some View {
        if live {
            TimelineView(.periodic(from: .now, by: 10)) { context in
                VStack(alignment: .leading, spacing: 3) {
                    line {
                        Text(summary.current?.verb ?? "Thinking").fontWeight(.semibold).foregroundStyle(.primary).layoutPriority(1)
                        if let object = summary.current?.object, !object.isEmpty {
                            Text(object).font(Theme.Typeface.codeSmall).foregroundStyle(Theme.Palette.muted)
                        }
                    }
                    if summary.started != nil {
                        Text(summary.label(now: context.date))
                            .font(.caption)
                            .foregroundStyle(Theme.Palette.muted)
                            .padding(.leading, 15)
                    }
                }
                .workCard()
            }
        } else {
            line { Text(summary.label()).foregroundStyle(Theme.Palette.muted) }.workCard()
        }
    }

    private func line(@ViewBuilder _ text: () -> some View) -> some View {
        HStack(spacing: 8) {
            Circle().fill(live ? Theme.Palette.unread : Theme.Palette.subtle.opacity(0.7)).frame(width: 7, height: 7)
            text()
            Spacer(minLength: 0)
            // Thinking has no details to open yet.
            if !live || summary.started != nil {
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.muted)
            }
        }
        .font(.footnote.weight(.medium).monospacedDigit())
        .lineLimit(1)
    }
}

private extension View {
    func workCard() -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(Theme.Palette.panel, in: Theme.shape(Theme.Radius.control))
            .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 1))
            .contentShape(Rectangle())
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


/// Tells its page when it starts to leave the screen, before the transition
/// runs: SwiftUI's `onDisappear` comes only after it.
private struct LeavingPage: UIViewControllerRepresentable {
    let leaving: () -> Void

    func makeUIViewController(context: Context) -> Watcher { Watcher() }
    func updateUIViewController(_ watcher: Watcher, context: Context) { watcher.leaving = leaving }

    final class Watcher: UIViewController {
        var leaving: (() -> Void)?

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            leaving?()
            view.window?.endEditing(true)
        }
    }
}
