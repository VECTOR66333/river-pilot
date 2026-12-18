import RiverPilotKit
import SwiftUI

// MARK: - Computer

/// How the phone reaches a computer now, in a word.
enum NewThreadRoute: Equatable {
    case direct, relayed, proxied, connecting, offline

    var words: String {
        switch self {
        case .direct: "Direct"
        case .relayed: "Relayed"
        case .proxied: "Via computer"
        case .connecting: "Connecting"
        case .offline: "Offline"
        }
    }

    var color: Color {
        switch self {
        case .direct: Theme.Palette.success
        case .relayed: Theme.Palette.warning
        case .proxied, .connecting: Theme.Palette.muted
        case .offline: Theme.Palette.error
        }
    }

    /// As Settings reads it: a computer the phone is not paired with is reached through one it is.
    init(_ host: HostState, model: AppModel) {
        guard host.online else {
            self = .offline
            return
        }
        guard let pairing = model.pairing(for: host.id) else {
            self = model.isSample ? .direct : .proxied
            return
        }
        guard pairing.movedToIroh else {
            self = .direct
            return
        }
        switch model.connectionPaths[host.id]?.kind {
        case .relayed: self = .relayed
        case .direct: self = .direct
        default: self = model.isSample ? .direct : .connecting
        }
    }
}

/// The computers a thread can start on: each with its name, how the phone
/// reaches it, and the folder its threads start in.
struct NewThreadComputerSheet: View {
    let model: AppModel
    let selected: String?
    let defaultFolders: [String: String]
    let pick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    let hosts = model.store.hosts
                    ForEach(hosts) { host in
                        RowDivider(first: host.id == hosts.first?.id, inset: 46)
                        row(host)
                    }
                }
                .riverPilotCard()
                .padding(.horizontal, Theme.Metrics.reading)
                .padding(.vertical, 12)
            }
            .background(Theme.Palette.page)
            .navigationTitle("Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("new-thread-computer-cancel")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ host: HostState) -> some View {
        let name = ThreadHostAvailability.cleanHostDisplayName(host.name) ?? host.name
        let route = NewThreadRoute(host, model: model)
        let waits = !host.startsThreads && model.store.queuesNewThreads(host: host.id)
        let usable = host.startsThreads || waits
        let folder = defaultFolders[host.id].map(FolderLabel.short)
        let detail = !usable ? "Cannot start threads from the phone" : waits ? "Starts when it reconnects" : folder ?? "Default folder"
        return Button {
            pick(host.id)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: HostGlyph.isLaptop(name) ? "laptopcomputer" : "server.rack")
                    .font(.body)
                    .foregroundStyle(usable ? Color.primary : Theme.Palette.subtle)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(name)
                            .font(Theme.Typeface.body.weight(.semibold))
                            .foregroundStyle(usable ? Color.primary : Theme.Palette.muted)
                            .lineLimit(1)
                        Text(route.words)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(route.color)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(route.color.opacity(0.12), in: Capsule())
                            .fixedSize()
                    }
                    HStack(spacing: 4) {
                        if usable && !waits { Image(systemName: "folder").font(.caption2) }
                        Text(detail).lineLimit(1).truncationMode(.middle)
                    }
                    .font(Theme.Typeface.detail)
                    .foregroundStyle(Theme.Palette.muted)
                }
                Spacer(minLength: 0)
                if host.id == selected {
                    Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.Palette.accent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!usable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue("\(route.words), \(detail)")
        .accessibilityAddTraits(host.id == selected ? .isSelected : [])
        .accessibilityIdentifier("new-thread-computer-\(host.id)")
    }
}

// MARK: - Folder

/// The folder a new thread works in: the ones used lately, searched, or any
/// folder on the computer, browsed.
struct NewThreadFolderSheet: View {
    let model: AppModel
    let host: HostState
    let chosen: String?
    /// The folder the computer uses when none is picked, when the phone knows it.
    let implied: String?
    let choose: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var browsing: BrowseStart?

    private struct BrowseStart: Hashable { let path: String? }

    private var name: String { ThreadHostAvailability.cleanHostDisplayName(host.name) ?? host.name }

    /// The live row, so the list follows the computer coming and going.
    private var live: HostState { model.store.host(host.id) ?? host }

    var body: some View {
        let recents = RecentFolders.listed(
            recents: RecentFolders.load(model.defaults, host: host.id), threads: live.snapshot?.threads ?? [], query: query)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    search
                    VStack(spacing: 0) {
                        action(
                            "Default folder", detail: implied.map(FolderLabel.short) ?? "\(name) chooses", systemImage: "arrow.uturn.backward",
                            selected: chosen == nil, id: "new-thread-folder-default"
                        ) { finish(nil) }
                        RowDivider(first: false, inset: 46)
                        action(
                            "Browse \(name)…", detail: live.online ? "Any folder on this computer" : "\(name) is offline",
                            systemImage: "externaldrive", selected: false, id: "new-thread-folder-browse", chevron: true
                        ) { browsing = BrowseStart(path: chosen) }
                        .disabled(!live.online)
                    }
                    .riverPilotCard()

                    Text("Recent folders on \(name)")
                        .font(Theme.Typeface.label)
                        .foregroundStyle(Theme.Palette.muted)
                        .padding(.horizontal, 4)
                    if recents.isEmpty {
                        Text(query.isEmpty ? "No folders used yet." : "No folder matches.")
                            .font(Theme.Typeface.body)
                            .foregroundStyle(Theme.Palette.muted)
                            .padding(.horizontal, 4)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(recents, id: \.self) { path in
                                RowDivider(first: path == recents.first, inset: 46)
                                action(
                                    RemoteFolder.name(of: path), detail: FolderLabel.short(path), systemImage: "folder",
                                    selected: path == chosen, id: "new-thread-folder-recent-\(path)"
                                ) { finish(path) }
                            }
                        }
                        .riverPilotCard()
                    }
                }
                .padding(.horizontal, Theme.Metrics.reading)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.Palette.page)
            .navigationTitle("Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("new-thread-folder-cancel")
                }
            }
            .navigationDestination(item: $browsing) { start in
                RemoteFolderBrowser(store: model.store, host: host.id, hostName: name, start: start.path) { finish($0) }
            }
        }
        .presentationDetents([.large])
    }

    private func finish(_ path: String?) {
        choose(path)
        dismiss()
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.footnote.weight(.medium)).foregroundStyle(Theme.Palette.muted)
            TextField("Search recent folders", text: $query)
                .font(Theme.Typeface.body)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("new-thread-folder-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.footnote).foregroundStyle(Theme.Palette.subtle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("new-thread-folder-search-clear")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Theme.Palette.surface, in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 0.5))
    }

    private func action(
        _ title: String, detail: String, systemImage: String, selected: Bool, id: String, chevron: Bool = false,
        run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            FolderRowLabel(title: title, detail: detail, systemImage: systemImage, selected: selected, chevron: chevron)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct FolderRowLabel: View {
    let title: String
    var detail: String?
    let systemImage: String
    var selected = false
    var chevron = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(enabled ? Theme.Palette.muted : Theme.Palette.subtle)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(selected ? Theme.Typeface.body.weight(.semibold) : Theme.Typeface.body)
                    .foregroundStyle(enabled ? Color.primary : Theme.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail).font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.Palette.accent)
            } else if chevron {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}

/// One computer's folders, a level at a time (`list_dir`): into a folder, up
/// to the one above, and "Choose" for the one shown.
struct RemoteFolderBrowser: View {
    let store: ThreadStore
    let host: String
    let hostName: String
    /// Where to open; `nil`, or a folder that is gone, opens the computer's default workspace.
    let start: String?
    let choose: (String) -> Void

    @State private var folder: RemoteFolder?
    /// The folder asked for and not yet answered; the list it replaces stays up meanwhile.
    @State private var loading: String?
    @State private var isLoading = true
    @State private var failure: String?
    /// Counts requests, so an answer to an older one is dropped.
    @State private var asked = 0

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if let failure {
                        Text(failure)
                            .font(.footnote)
                            .foregroundStyle(Theme.Palette.error)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 4)
                            .accessibilityIdentifier("folder-browser-error")
                    }
                    if let folder {
                        if folder.entries.isEmpty {
                            Text("No folders in here.").font(Theme.Typeface.body).foregroundStyle(Theme.Palette.muted).padding(.horizontal, 4)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(folder.entries) { entry in
                                    RowDivider(first: entry.id == folder.entries.first?.id, inset: 46)
                                    Button { load(entry.path) } label: {
                                        FolderRowLabel(
                                            title: entry.name, detail: entry.isGitRepo ? "Git repository" : nil,
                                            systemImage: entry.isGitRepo ? "arrow.triangle.branch" : "folder", chevron: true)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("folder-browser-entry-\(entry.name)")
                                }
                            }
                            .riverPilotCard()
                            .opacity(isLoading ? 0.5 : 1)
                        }
                    } else if isLoading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Reading \(hostName)…").font(Theme.Typeface.body).foregroundStyle(Theme.Palette.muted)
                        }
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("folder-browser-loading")
                    }
                }
                .padding(.horizontal, Theme.Metrics.reading)
                .padding(.vertical, 12)
            }
            Button {
                if let folder { choose(folder.path) }
            } label: {
                Text(folder.map { "Choose “\($0.name)”" } ?? "Choose").frame(maxWidth: .infinity)
            }
            .buttonStyle(InkButtonStyle())
            .disabled(folder == nil || isLoading)
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .background(Theme.Palette.page)
            .overlay(alignment: .top) { Rectangle().fill(Theme.Palette.border).frame(height: 0.5) }
            .accessibilityIdentifier("folder-browser-choose")
        }
        .background(Theme.Palette.page)
        .navigationTitle(hostName)
        .navigationBarTitleDisplayMode(.inline)
        .task { if folder == nil { load(start) } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                if let parent = folder?.parent { load(parent) }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.footnote.weight(.bold))
                    .frame(width: 34, height: 34)
                    .background(Theme.Palette.inset, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(folder?.parent == nil || isLoading ? Theme.Palette.subtle : Color.primary)
            .disabled(folder?.parent == nil || isLoading)
            .accessibilityLabel("Up one folder")
            .accessibilityIdentifier("folder-browser-up")
            VStack(alignment: .leading, spacing: 2) {
                Text(folder?.name ?? loading.map(RemoteFolder.name(of:)) ?? hostName)
                    .font(Theme.Typeface.body.weight(.semibold))
                    .lineLimit(1)
                Text(loading ?? folder?.path ?? "")
                    .font(Theme.Typeface.codeSmall)
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .accessibilityIdentifier("folder-browser-path")
            }
            Spacer(minLength: 0)
            if isLoading && folder != nil { ProgressView().controlSize(.small) }
        }
    }

    /// Asks for `path` and shows it when the computer answers; the tap is
    /// acknowledged at once, and a refusal leaves the folder shown as it was.
    private func load(_ path: String?) {
        asked += 1
        let request = asked
        loading = path
        isLoading = true
        failure = nil
        Task {
            do {
                let listed = try await store.listFolder(host: host, path: path)
                guard request == asked else { return }
                folder = listed
            } catch {
                guard request == asked else { return }
                // A folder that is gone: start from the computer's default instead.
                if folder == nil, path != nil, !(error is NewThreadError), case RelayError.hostError = error {
                    load(nil)
                    return
                }
                failure = Self.failureText(error, hostName: hostName)
            }
            loading = nil
            isLoading = false
        }
    }

    static func failureText(_ error: any Error, hostName: String) -> String {
        switch error {
        case NewThreadError.updateNeeded: "Update River Pilot on \(hostName) to browse its folders from the phone."
        case RelayError.hostError(_, _, let message): "\(hostName) could not open that folder: \(message)"
        default: "\(hostName) did not answer. Check the connection and try again."
        }
    }
}

// MARK: - Model

/// The model, reasoning effort and context window a new thread starts with,
/// from the computer's own catalog; none picked is the computer's default.
struct NewThreadModelSheet: View {
    let store: ThreadStore
    let host: String
    let chosen: ModelSettings?
    let choose: (ModelSettings?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: Catalog = .loading
    @State private var picked: ModelSettings?
    @State private var query = ""

    private enum Catalog {
        case loading
        case loaded(ModelList)
        case failed(String)
    }

    init(store: ThreadStore, host: String, chosen: ModelSettings?, choose: @escaping (ModelSettings?) -> Void) {
        self.store = store
        self.host = host
        self.chosen = chosen
        self.choose = choose
        _picked = State(initialValue: chosen)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch catalog {
                case .loading:
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading models…").font(Theme.Typeface.body).foregroundStyle(Theme.Palette.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("new-thread-model-loading")
                case .failed(let reason):
                    VStack(spacing: 12) {
                        Text(reason)
                            .font(Theme.Typeface.body)
                            .foregroundStyle(Theme.Palette.muted)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("new-thread-model-error")
                        Button("Try Again") { load() }
                            .buttonStyle(OutlineButtonStyle())
                            .accessibilityIdentifier("new-thread-model-retry")
                    }
                    .padding(Theme.Metrics.margin)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .loaded(let list):
                    loaded(list)
                }
            }
            .background(Theme.Palette.page)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("new-thread-model-cancel")
                }
            }
        }
        .presentationDetents([.large])
        .task { load() }
    }

    private func load() {
        catalog = .loading
        Task {
            do {
                catalog = .loaded(try await store.models(host: host))
            } catch StoreError.modelSettingsUnsupported {
                catalog = .failed(StoreError.modelSettingsUnsupported.localizedDescription)
            } catch {
                catalog = .failed("The models could not be loaded. Check the connection and try again.")
            }
        }
    }

    private func loaded(_ list: ModelList) -> some View {
        let fallback = ModelSettings(model: list.defaultModel, effort: list.effort(for: list.defaultModel, desired: list.defaultEffort))
        let shown = picked ?? fallback
        let option = list.option(shown.model)
        let rows = list.listed(current: (chosen ?? fallback).model, query: query)
        let efforts = option?.efforts ?? []
        let windows = option?.contextWindows ?? []
        return VStack(spacing: 0) {
            search.padding(.horizontal, Theme.Metrics.margin).padding(.vertical, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty {
                        Text("No model matches.")
                            .font(Theme.Typeface.body)
                            .foregroundStyle(Theme.Palette.muted)
                            .padding(14)
                    } else {
                        ForEach(rows) { row in
                            RowDivider(first: row.id == rows.first?.id, inset: 42)
                            modelRow(row, selected: row.id == shown.model, isDefault: row.id == list.defaultModel) {
                                // An effort or window the new model does not take falls back, as on a thread.
                                picked = ModelSettings(
                                    model: row.id, effort: list.effort(for: row.id, desired: shown.effort),
                                    contextWindow: list.window(for: row.id, desired: shown.contextWindow))
                            }
                        }
                    }
                }
                .riverPilotCard()
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            VStack(alignment: .leading, spacing: 12) {
                if !efforts.isEmpty {
                    group("Reasoning effort") {
                        ForEach(efforts, id: \.self) { effort in
                            choice(effort, selected: effort == shown.effort, id: "new-thread-effort-\(effort)") {
                                picked = ModelSettings(model: shown.model, effort: effort, contextWindow: shown.contextWindow)
                            }
                        }
                    }
                }
                if windows.count > 1 {
                    group("Context window") {
                        choice(
                            "Default (\(ModelList.windowLabel(windows[0])))",
                            selected: shown.contextWindow == nil || shown.contextWindow == windows[0], id: "new-thread-window-default"
                        ) {
                            picked = ModelSettings(model: shown.model, effort: shown.effort, contextWindow: nil)
                        }
                        ForEach(Array(windows.dropFirst()), id: \.self) { window in
                            choice(ModelList.windowLabel(window), selected: shown.contextWindow == window, id: "new-thread-window-\(window)") {
                                picked = ModelSettings(model: shown.model, effort: shown.effort, contextWindow: window)
                            }
                        }
                    }
                }
                HStack(spacing: 10) {
                    Button("Computer’s Default") {
                        choose(nil)
                        dismiss()
                    }
                    .buttonStyle(OutlineButtonStyle())
                    .accessibilityIdentifier("new-thread-model-default")
                    Button {
                        // Picking exactly the default is no choice: the thread stays on the older call.
                        choose(picked == fallback ? nil : picked)
                        dismiss()
                    } label: {
                        Text("Use").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(InkButtonStyle())
                    .accessibilityIdentifier("new-thread-model-use")
                }
            }
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .background(Theme.Palette.page)
            .overlay(alignment: .top) { Rectangle().fill(Theme.Palette.border).frame(height: 0.5) }
        }
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.footnote.weight(.medium)).foregroundStyle(Theme.Palette.muted)
            TextField("Search models", text: $query)
                .font(Theme.Typeface.body)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("new-thread-model-search")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Theme.Palette.surface, in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 0.5))
    }

    private func modelRow(_ row: ModelOption, selected: Bool, isDefault: Bool, pick: @escaping () -> Void) -> some View {
        let detail = [row.owner, isDefault ? "Default" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return Button(action: pick) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(selected ? Theme.Palette.accent : Theme.Palette.subtle)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.id)
                        .font(selected ? Theme.Typeface.body.weight(.semibold) : Theme.Typeface.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !detail.isEmpty {
                        Text(detail).font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("new-thread-model-\(row.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func group(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { content() }
            }
        }
    }

    private func choice(_ label: String, selected: Bool, id: String, pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            Text(label)
                .font(.footnote.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.Palette.page : Color.primary)
                .padding(.horizontal, 13)
                .frame(minHeight: 34)
                .background(selected ? Theme.Palette.accent : Theme.Palette.surface, in: Capsule())
                .overlay {
                    if !selected { Capsule().stroke(Theme.Palette.border, lineWidth: 0.5) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Threads that wait

/// The new threads that wait for a computer that is away, each with what it
/// waits for, and Discard; one its computer refused says why and can go again.
/// Empty when none waits. The thread list can show the same rows.
struct QueuedThreadsList: View {
    let model: AppModel

    var body: some View {
        let queued = model.store.queuedThreads
        if !queued.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Waiting to start")
                    .font(Theme.Typeface.label)
                    .foregroundStyle(Theme.Palette.muted)
                    .padding(.horizontal, 4)
                VStack(spacing: 0) {
                    ForEach(queued) { thread in
                        RowDivider(first: thread.id == queued.first?.id, inset: 14)
                        row(thread)
                    }
                }
                .riverPilotCard()
            }
            .accessibilityIdentifier("queued-threads")
        }
    }

    private func row(_ thread: QueuedThread) -> some View {
        let host = model.store.host(thread.request.host)
        let name = host.flatMap { ThreadHostAvailability.cleanHostDisplayName($0.name) } ?? "its computer"
        let title = thread.request.prompt.split(separator: "\n").first.map(String.init) ?? "New thread"
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: thread.error == nil ? "clock" : "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(thread.error == nil ? Theme.Palette.muted : Theme.Palette.error)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? "New thread" : title).font(Theme.Typeface.body).lineLimit(2)
                Text(thread.error ?? (host?.online == true ? "Starting on \(name)…" : "Unsent · starts when \(name) reconnects"))
                    .font(Theme.Typeface.detail)
                    .foregroundStyle(thread.error == nil ? Theme.Palette.muted : Theme.Palette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Menu {
                if thread.error != nil {
                    Button("Try Again", systemImage: "arrow.clockwise") { model.store.retryQueuedThread(thread.id) }
                        .accessibilityIdentifier("queued-thread-retry")
                }
                Button("Copy Message", systemImage: "doc.on.doc") { UIPasteboard.general.string = thread.request.prompt }
                    .accessibilityIdentifier("queued-thread-copy")
                Button("Discard", systemImage: "trash", role: .destructive) { model.store.discardQueuedThread(thread.id) }
                    .accessibilityIdentifier("queued-thread-discard")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Theme.Palette.muted)
                    .frame(width: 44, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Waiting thread")
            .accessibilityIdentifier("queued-thread-menu-\(thread.id)")
        }
        .padding(.leading, 14)
        .padding(.vertical, 10)
    }
}
