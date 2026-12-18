import PhotosUI
import RiverPilotKit
import SwiftUI

/// Starts a thread: the computer it runs on, the warp it joins, the folder it
/// works in, its model, its files, and its first message. The thread opens
/// once the computer has it; for a computer that is away it waits in the
/// outbox and starts when the computer is back.
struct NewMessageView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// The computer picked here or by the warp that opened the sheet; else the one the root pages show.
    @State private var chosenHost: String?
    @State private var chosenWarp: Warp?
    @State private var draft = ""
    /// The folder picked here; `nil` leaves it to the computer, which uses the warp's.
    @State private var chosenFolder: String?
    /// The model picked here; `nil` is the computer's default.
    @State private var chosenModel: ModelSettings?
    @State private var newWorktree = false
    @State private var branch = ""
    /// Holds the files attached here; no thread owns them yet.
    @State private var session: ComposerSession
    @State private var attacher = ComposerAttacher()
    @State private var starting = false
    @State private var failure: String?
    /// The last attempt to start a thread. A retry of the same text, warp and
    /// options reuses its IDs, so it finishes that thread; an edit is a new thread.
    @State private var attempt: NewThreadAttempt?
    @State private var picking: Picking?
    /// Each computer's default workspace, as it last said (`list_dir` with no path).
    @State private var defaultFolders: [String: String] = [:]
    @FocusState private var focused: Bool

    private enum Picking: String, Identifiable {
        case computer, folder, model
        var id: String { rawValue }
    }

    init(model: AppModel, warp: Warp? = nil, host: String? = nil) {
        self.model = model
        _chosenWarp = State(initialValue: warp)
        _chosenHost = State(initialValue: host)
        _session = State(initialValue: model.store.newThreadComposer())
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var attachments: [Attachment] { Array(session.draft.attachments.prefix(NewThreadRequest.attachmentLimit)) }

    private var options: NewThreadOptions {
        NewThreadOptions(
            cwd: chosenFolder, createWorktree: newWorktree, branch: newWorktree ? branch : "",
            model: chosenModel, attachments: attachments)
    }

    /// True when the composer still matches an existing failed creation attempt;
    /// retries keep that attempt's exact `(hostId, id, request, warp)` even if
    /// the warp was dissolved after the host already accepted the first call.
    private var activeWarp: Warp? {
        NewThreadAttempt.resolvedWarp(chosenWarp, in: host?.warps ?? [], attempt: attempt, text: trimmedDraft)
    }

    /// The computer a new thread starts on: pinned to an unchanged failed attempt's
    /// original host so unified-mode failover never duplicates a thread on
    /// another computer, otherwise the one picked, or the host the root pages show.
    private var host: HostState? {
        NewThreadAttempt.resolvedHost(attempt: attempt, text: trimmedDraft, warp: chosenWarp?.id, chosen: chosenHost, model: model)
    }

    /// The host's warps, in its sidebar's order.
    private var warps: [Warp] {
        guard let host else { return [] }
        return WarpArrangement(
            hostId: host.id, placement: .active,
            sections: ThreadGrouping.byWarp(hosts: model.store.hosts, orderingHost: host.id, placement: .active)
        ).warps
    }

    var body: some View {
        let host = host
        let queues = host.map { !$0.startsThreads && model.store.queuesNewThreads(host: $0.id) } ?? false
        let canStart = host?.startsThreads == true || queues
        let name = host.flatMap { ThreadHostAvailability.cleanHostDisplayName($0.name) } ?? "This computer"
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            computerPill(host)
                            warpPill
                        }
                        folderPill(host)
                    }
                    .disabled(starting)
                    prompt(host: host, canStart: canStart, queues: queues)
                    worktree
                        .disabled(starting)
                    if let failure {
                        note(failure, Theme.Palette.error).accessibilityIdentifier("new-thread-error")
                    } else if queues {
                        note("\(name) is offline. The thread starts when it reconnects.", Theme.Palette.muted)
                            .accessibilityIdentifier("new-thread-offline-note")
                    } else if !canStart {
                        note("\(name) cannot start threads right now.", Theme.Palette.muted)
                    }
                    QueuedThreadsList(model: model)
                }
                .padding(.horizontal, Theme.Metrics.reading)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.Palette.page)
            .navigationTitle("New Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // A thread being started cannot be called back, so the sheet stays until the computer answers.
                    Button("Cancel") { dismiss() }
                        .disabled(starting)
                        .accessibilityIdentifier("new-thread-cancel")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(starting)
        .environment(\.attachmentSource, host.map { AttachmentSource(store: model.store, host: $0.id, cwd: chosenFolder) })
        .onAppear { focused = true }
        .task { await loadDefaultFolders() }
        .sheet(item: $picking) { which in
            switch which {
            case .computer:
                NewThreadComputerSheet(model: model, selected: host?.id, defaultFolders: defaultFolders) { pick($0) }
            case .folder:
                if let host {
                    NewThreadFolderSheet(
                        model: model, host: host, chosen: chosenFolder,
                        implied: RecentFolders.warpFolder(activeWarp?.id, threads: host.snapshot?.threads ?? []) ?? defaultFolders[host.id]
                    ) { chosenFolder = $0 }
                }
            case .model:
                if let host {
                    NewThreadModelSheet(store: model.store, host: host.id, chosen: chosenModel) { chosenModel = $0 }
                }
            }
        }
        .photosPicker(
            isPresented: $attacher.pickingPhotos,
            selection: $attacher.selectedPhotos,
            maxSelectionCount: max(1, NewThreadRequest.attachmentLimit - attachments.count),
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: attacher.selectedPhotos) { _, picked in
            guard !picked.isEmpty, let host else { return }
            attacher.uploadPhotos(Array(picked.prefix(room)), host: host.id, store: model.store, session: session)
        }
        .fileImporter(isPresented: $attacher.pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard let host else { return }
            let left = room
            attacher.uploadFiles(result.map { Array($0.prefix(left)) }, host: host.id, store: model.store, session: session)
        }
        .onChange(of: session.draft.attachments.count) { _, count in
            // Two pickers in a row can pass the limit between them.
            if count > NewThreadRequest.attachmentLimit {
                session.draft.attachments = Array(session.draft.attachments.prefix(NewThreadRequest.attachmentLimit))
            }
        }
    }

    /// How many more files this thread takes.
    private var room: Int { max(0, NewThreadRequest.attachmentLimit - session.draft.attachments.count) }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.footnote).foregroundStyle(color).padding(.horizontal, 4).fixedSize(horizontal: false, vertical: true)
    }

    private func computerPill(_ host: HostState?) -> some View {
        let name = host.flatMap { ThreadHostAvailability.cleanHostDisplayName($0.name) } ?? "Choose a computer"
        return Button { picking = .computer } label: {
            pill(name, systemImage: HostGlyph.isLaptop(name) ? "laptopcomputer" : "server.rack") {
                Circle().fill(host?.online == true ? Theme.Palette.success : Theme.Palette.error).frame(width: 7, height: 7)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Computer")
        .accessibilityValue(host?.online == true ? name : "\(name), offline")
        .accessibilityIdentifier("new-thread-computer")
    }

    /// Which warp a new thread joins; it works in that warp's folder unless another is picked.
    private var warpPill: some View {
        let shown = activeWarp
        return Menu {
            Button("No warp") { chosenWarp = nil }
                .accessibilityIdentifier("new-thread-warp-none")
            ForEach(warps) { warp in
                Button(warp.name) { chosenWarp = warp }
                    .accessibilityIdentifier("new-thread-warp-\(warp.id)")
            }
        } label: {
            pill(shown?.name ?? "No warp", systemImage: "square.stack.3d.up", tint: shown.map { Theme.Palette.warp($0.color) }) {
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
        }
        .accessibilityLabel("Warp")
        .accessibilityValue(shown?.name ?? "No warp")
        .accessibilityIdentifier("new-thread-chosenWarp")
    }

    /// Where the thread works: the folder picked, else the warp's, else the computer's default.
    private func folderPill(_ host: HostState?) -> some View {
        let implied = host.flatMap { RecentFolders.warpFolder(activeWarp?.id, threads: $0.snapshot?.threads ?? []) ?? defaultFolders[$0.id] }
        let title = chosenFolder.map(FolderLabel.short) ?? implied.map(FolderLabel.short) ?? "Default folder"
        let detail = chosenFolder != nil ? nil : activeWarp != nil && implied != nil ? "Warp’s folder" : "Default"
        return Button { picking = .folder } label: {
            pill(title, systemImage: "folder") {
                if let detail { Text(detail).font(.caption).foregroundStyle(Theme.Palette.muted) }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
        }
        .buttonStyle(.plain)
        .disabled(host == nil)
        .accessibilityLabel("Folder")
        .accessibilityValue(chosenFolder ?? implied.map { "\($0), \(detail ?? "")" } ?? "Default folder")
        .accessibilityIdentifier("new-thread-folder")
    }

    private func pill(_ title: String, systemImage: String, tint: Color? = nil, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).font(.caption.weight(.semibold)).foregroundStyle(tint ?? Theme.Palette.muted)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tint ?? Color.primary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Theme.Palette.card, in: Capsule())
        .overlay(Capsule().stroke(Theme.Palette.border, lineWidth: 1))
        .contentShape(Capsule())
    }

    private func prompt(host: HostState?, canStart: Bool, queues: Bool) -> some View {
        let text = trimmedDraft
        let uploading = session.isUploading
        let ready = (!text.isEmpty || !attachments.isEmpty) && canStart && !starting && !uploading
        return VStack(alignment: .leading, spacing: 8) {
            ComposerAttachmentsStrip(
                attachments: attachments, locked: uploading || starting,
                onRemove: { target in session.draft.attachments.removeAll { $0 == target } })
            if let status = session.uploadError ?? (uploading ? "Attaching…" : nil) {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(session.uploadError != nil ? Theme.Palette.error : Theme.Palette.muted)
                    .accessibilityIdentifier("new-thread-attach-status")
            }
            TextField("Ask River Pilot to investigate, plan, or build…", text: $draft, axis: .vertical)
                .font(Theme.Typeface.threadRow)
                .lineLimit(4...14)
                .frame(maxWidth: .infinity, minHeight: 90, alignment: .topLeading)
                .padding(.horizontal, 6)
                .focused($focused)
                .disabled(starting)
                .accessibilityIdentifier("new-message-text")
            HStack(spacing: 8) {
                if let host, host.online, host.snapshot?.capabilities?.attachments == true {
                    attachButton(uploading: uploading)
                }
                if let host, chosenModel != nil || (host.online && host.snapshot?.capabilities?.modelSettings == true) {
                    modelButton
                }
                Spacer(minLength: 0)
                Button { start(text) } label: {
                    // A round arrow as tall as the model and attach controls beside it; the touch area stays 44 pt.
                    Group {
                        if starting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: queues ? "clock" : "arrow.up").font(.subheadline.weight(.bold))
                        }
                    }
                    .foregroundStyle(ready ? Theme.Palette.card : Theme.Palette.subtle)
                    .frame(width: 34, height: 34)
                    .background(ready ? Theme.Palette.accent : Theme.Palette.inset, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(starting ? "Starting…" : queues ? "Send When Online" : "Start Thread")
                .buttonStyle(.plain)
                .disabled(!ready)
                .accessibilityIdentifier("new-message-send")
            }
            .disabled(starting)
        }
        .padding(.top, 14)
        .padding(.horizontal, 8)
        .padding(.bottom, 3)
        .background(Theme.Palette.card, in: Theme.shape(Theme.Radius.card))
        .overlay(Theme.shape(Theme.Radius.card).stroke(Theme.Palette.border, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }

    private func attachButton(uploading: Bool) -> some View {
        let full = room == 0
        return Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { attacher.pickingPhotos = true }
                .accessibilityIdentifier("new-thread-attach-photos")
            Button("Choose Files…", systemImage: "doc") { attacher.pickingFiles = true }
                .accessibilityIdentifier("new-thread-attach-files")
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(full || uploading ? Theme.Palette.subtle : Color.primary)
                .frame(width: 34, height: 34)
                .background(Theme.Palette.inset, in: Circle())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(full || uploading)
        .accessibilityLabel(full ? "Attach, \(NewThreadRequest.attachmentLimit) files at most" : "Attach")
        .accessibilityIdentifier("new-thread-attach")
    }

    private var modelButton: some View {
        let label = chosenModel.map {
            ModelSelectionPresentation.shortLabel(model: $0.model, effort: $0.effort, contextWindow: $0.contextWindow)
        } ?? "Default model"
        return Button { picking = .model } label: {
            Text(label).font(.footnote.weight(.medium)).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(Theme.Palette.inset, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model")
        .accessibilityValue(label)
        .accessibilityIdentifier("new-thread-model")
    }

    /// Off unless asked for: a computer on an older River Pilot refuses a thread that asks for one.
    private var worktree: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: $newWorktree) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("New git worktree").font(Theme.Typeface.body.weight(.medium))
                    Text("The thread works on its own branch, in its own copy of the folder.")
                        .font(Theme.Typeface.detail)
                        .foregroundStyle(Theme.Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.Palette.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .accessibilityIdentifier("new-thread-worktree")
            if newWorktree {
                RowDivider(first: false, inset: 14)
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").font(.footnote).foregroundStyle(Theme.Palette.muted)
                    TextField("Branch name (optional)", text: $branch)
                        .font(Theme.Typeface.body)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("new-thread-branch")
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
        }
        .riverPilotCard()
    }

    /// Another computer has warps, folders, models and files of its own, and a thread started there is a new one.
    private func pick(_ id: String) {
        guard id != host?.id else { return }
        chosenHost = id
        chosenWarp = nil
        chosenFolder = nil
        chosenModel = nil
        // Clearing, not emptying: a file still on its way to the computer left behind is then dropped as it lands.
        session.draft.clear()
        attempt = nil
        failure = nil
    }

    /// Asks each computer that is here for its default workspace, for the
    /// folder pill and the computer rows; one that does not answer shows none.
    private func loadDefaultFolders() async {
        for host in model.store.hosts {
            if let saved = model.defaults.string(forKey: FolderLabel.defaultKey(host: host.id)) { defaultFolders[host.id] = saved }
        }
        await withTaskGroup(of: (String, String?).self) { group in
            for host in model.store.hosts where host.online {
                let store = model.store
                let id = host.id
                group.addTask { (id, try? await store.listFolder(host: id).path) }
            }
            for await (id, path) in group {
                guard let path else { continue }
                defaultFolders[id] = path
                model.defaults.set(path, forKey: FolderLabel.defaultKey(host: id))
            }
        }
    }

    private func start(_ text: String) {
        guard let host, !starting, !text.isEmpty || !attachments.isEmpty else { return }
        let warp = activeWarp
        if chosenWarp != nil && warp == nil { chosenWarp = nil }
        let current = NewThreadAttempt.resolve(existing: attempt, hostId: host.id, text: text, warp: warp?.id, options: options)
        attempt = current
        starting = true
        failure = nil
        let asked = current.asked
        Task {
            do {
                let outcome = try await model.store.submitThread(asked)
                if let cwd = asked.cwd { RecentFolders.record(cwd, host: asked.host, in: model.defaults) }
                dismiss()
                if case .started(let key) = outcome { model.open(host: key.host, thread: key.thread) }
            } catch {
                // The draft stays as typed; a retry sends the same IDs.
                failure = NewThreadAttempt.failureText(error)
                starting = false
            }
        }
    }
}

extension HostState {
    /// This computer is here and starts the threads a phone asks for.
    var startsThreads: Bool { online && snapshot?.capabilities?.newThreads == true }
}

/// What the New Thread sheet sets beyond the message and its warp.
nonisolated struct NewThreadOptions: Equatable {
    var cwd: String?
    var createWorktree = false
    var branch = ""
    var model: ModelSettings?
    var attachments: [Attachment] = []
}

/// One attempt to start a thread: its IDs, target host, and exactly what it sends.
struct NewThreadAttempt: Equatable {
    let id = UUID().uuidString.lowercased()
    let request = UUID().uuidString.lowercased()
    let hostId: String
    let text: String
    let warp: String?
    var options = NewThreadOptions()

    /// What this attempt sends, the same on every retry. With no option set
    /// it is `create_thread`, which a computer on an older River Pilot serves.
    var asked: NewThreadRequest {
        NewThreadRequest(
            host: hostId, id: id, request: request, prompt: text, warp: warp, cwd: options.cwd,
            createWorktree: options.createWorktree, branch: options.branch, model: options.model?.model,
            effort: options.model?.effort, contextWindow: options.model?.contextWindow, attachments: options.attachments)
    }

    /// What the sheet says under the draft when the thread was not started.
    static func failureText(_ error: any Error) -> String {
        switch error {
        case let known as NewThreadError: known.localizedDescription
        case StoreError.newThreadsUnsupported: StoreError.newThreadsUnsupported.localizedDescription
        case RelayError.hostError(_, _, let message): "The computer did not start the thread: \(message)"
        default: "The thread was not started. Check the connection and try again."
        }
    }

    func matches(text: String, warp: String?) -> Bool {
        self.text == text && self.warp == warp
    }

    /// Pins retries of an unchanged failed attempt to its original computer so
    /// unified-mode failover cannot send the same request to another host.
    @MainActor
    static func resolvedHost(
        attempt: NewThreadAttempt?, text: String, warp: String?, chosen: String? = nil, model: AppModel
    ) -> HostState? {
        if let attempt, attempt.matches(text: text, warp: warp) {
            return model.store.host(attempt.hostId)
        }
        return chosen.flatMap(model.store.host) ?? model.selectedHost
    }

    /// Keeps `chosen` unchanged while retrying a matching failed attempt (so
    /// dissolving a warp after a lost reply never regenerates thread/request IDs);
    /// otherwise validates `chosen` against the target host's full warp list.
    static func resolvedWarp(
        _ chosen: Warp?, in hostWarps: [Warp], attempt: NewThreadAttempt? = nil, text: String = ""
    ) -> Warp? {
        if let attempt, attempt.matches(text: text, warp: chosen?.id) { return chosen }
        guard let chosen, hostWarps.contains(where: { $0.id == chosen.id }) else { return nil }
        return chosen
    }

    /// Reuses an unchanged failed attempt (preserving `id`, `request`, and `hostId`),
    /// or creates a fresh attempt for `hostId` when text, warp or an option changed.
    static func resolve(
        existing: NewThreadAttempt?, hostId: String, text: String, warp: String?, options: NewThreadOptions = NewThreadOptions()
    ) -> NewThreadAttempt {
        if let existing, existing.matches(text: text, warp: warp), existing.options == options {
            return existing
        }
        return NewThreadAttempt(hostId: hostId, text: text, warp: warp, options: options)
    }
}

/// How a folder on a computer reads on the phone.
nonisolated enum FolderLabel {
    static func defaultKey(host: String) -> String { "newThreadDefaultFolder.\(host)" }

    /// `path` with a home folder written as `~`.
    static func short(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.hasPrefix("/"), parts.count >= 2, ["Users", "home"].contains(String(parts[0])) else { return path }
        return (["~"] + parts.dropFirst(2).map(String.init)).joined(separator: "/")
    }
}
