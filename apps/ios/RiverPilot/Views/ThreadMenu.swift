import RiverPilotKit
import SwiftUI

/// What the thread's menu asks the conversation to show. Its dialogs live on the
/// conversation: a menu is gone by the time one would appear.
struct ThreadActions: Equatable {
    var renaming = false
    /// The title being typed while `renaming`.
    var title = ""
    /// A move that asks before it happens.
    var confirming: PlacementEdit?
    var stopping = false
    var failure: String?
    /// The user marked the thread unread while reading it: it stays so until they leave.
    var keptUnread = false
}

/// The loaded messages above the ones shown, and the ones still on the computer.
nonisolated enum EarlierHistory: Equatable {
    case none
    /// Loaded, and above the window the conversation shows.
    case hidden
    case onComputer
    case loading
}

/// The thread's ⋯ menu. Equatable, so a reply streaming into the conversation
/// around it does not build it again: it reads every thread to know which moves
/// it may offer.
struct ThreadMenu: View, Equatable {
    let model: AppModel
    let key: ThreadKey
    let thread: RiverPilotThread
    let pullRequest: URL?
    let earlier: EarlierHistory
    /// How the thread notifies: the conversation keeps it.
    let notify: ThreadNotify
    let chooseNotify: (ThreadNotify) -> Void
    @Binding var actions: ThreadActions
    /// Runs a move, after its confirmation where it has one.
    let place: (PlacementEdit) -> Void
    nonisolated static func == (a: ThreadMenu, b: ThreadMenu) -> Bool {
        a.key == b.key && a.thread == b.thread && a.pullRequest == b.pullRequest && a.earlier == b.earlier && a.notify == b.notify
    }

    var body: some View {
        let store = model.store
        let capabilities = store.host(key.host)?.snapshot?.capabilities
        let edits = store.placementEdits[key] ?? []
        Menu {
            Menu {
                Picker("Notifications", selection: Binding(get: { notify }, set: { chooseNotify($0) })) {
                    ForEach(ThreadNotify.allCases) { choice in
                        Label(choice.name, systemImage: choice.symbol).tag(choice)
                    }
                }
            } label: {
                Label("Notifications", systemImage: notify.symbol)
            }
            if capabilities?.documents == true {
                Button("Plans & Briefs", systemImage: "doc.text") { model.push(.docs(key.host)) }
            }
            switch earlier {
            case .none: EmptyView()
            case .hidden: Button("Load earlier history", systemImage: "arrow.up.circle") { store.revealEarlier(key) }
            case .onComputer: Button("Load earlier history", systemImage: "arrow.up.circle") { store.loadEarlier(key) }
            case .loading: Button("Loading earlier history…", systemImage: "arrow.up.circle") {}.disabled(true)
            }
            Button(thread.unread ? "Mark as read" : "Mark as unread", systemImage: thread.unread ? "checkmark.circle" : "circle.fill") {
                let unread = !thread.unread
                actions.keptUnread = unread
                Task { await store.act(host: key.host, .setUnread(threadId: key.thread, unread: unread)) }
            }
            if let pullRequest {
                Link(destination: pullRequest) { Label("Open pull request", systemImage: "arrow.triangle.pull") }
            }
            if capabilities?.titleEdits == true {
                Button("Rename…", systemImage: "pencil") {
                    actions.title = thread.title
                    actions.renaming = true
                }
            }
            if !edits.isEmpty {
                Section {
                    ForEach(edits, id: \.to) { edit in
                        Button(
                            edit.confirmation == nil ? edit.label : "\(edit.label)…", systemImage: edit.to.symbol,
                            role: edit.to == .retired ? .destructive : nil
                        ) {
                            if edit.confirmation == nil { place(edit) } else { actions.confirming = edit }
                        }
                    }
                }
            }
            if thread.isRunning {
                Section {
                    Button("Force stop…", systemImage: "xmark.octagon", role: .destructive) { actions.stopping = true }
                }
            }
        } label: {
            Label("Thread actions", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
        .accessibilityIdentifier("thread-menu")
    }
}

private extension Placement {
    var symbol: String {
        switch self {
        case .active: "tray.and.arrow.up"
        case .backlog: "tray.and.arrow.down"
        case .retired: "archivebox"
        }
    }
}

extension PlacementEdit {
    /// Why a move did not happen, in words for the person who asked for it.
    static func failure(_ error: Error) -> String {
        do { throw error }
        catch is PlacementRefused { return "The computer declined the move." }
        catch is PlacementChanged { return "The thread or connection changed. Check the list and try again." }
        catch RelayError.hostError(_, _, let reason) { return reason }
        catch RelayError.notConnected { return "Not sent. Reconnect and try again." }
        catch { return "Couldn’t confirm the move. Refresh the list before trying again." }
    }
}

/// The dialogs the thread's menu opens, and what they do.
struct ThreadActionDialogs: ViewModifier {
    let model: AppModel
    let key: ThreadKey
    let title: String
    @Binding var actions: ThreadActions
    let place: (PlacementEdit) -> Void

    func body(content: Content) -> some View {
        content
            .alert("Rename thread", isPresented: $actions.renaming) {
                TextField("Title", text: $actions.title)
                    .accessibilityIdentifier("rename-field")
                Button("Cancel", role: .cancel) {}
                Button("Save") { rename() }
            }
            .alert(
                actions.confirming?.to == .retired ? "Retire thread?" : "Move to Backlog?",
                isPresented: Binding(get: { actions.confirming != nil }, set: { if !$0 { actions.confirming = nil } }),
                presenting: actions.confirming
            ) { edit in
                Button("Cancel", role: .cancel) {}
                Button(edit.label, role: edit.to == .retired ? .destructive : nil) { place(edit) }
            } message: { edit in
                Text(edit.confirmation ?? "")
            }
            .alert("Force stop thread?", isPresented: $actions.stopping) {
                Button("Cancel", role: .cancel) {}
                Button("Force stop", role: .destructive) {
                    Task { await model.store.act(host: key.host, .killThread(threadId: key.thread)) }
                }
            } message: {
                Text("“\(title.isEmpty ? "Untitled" : title)” stops at once, with the tools it is running.")
            }
            .alert(
                "That did not happen",
                isPresented: Binding(get: { actions.failure != nil }, set: { if !$0 { actions.failure = nil } }),
                presenting: actions.failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { reason in
                Text(reason)
            }
    }

    private func rename() {
        let next = actions.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty, next != title else { return }
        Task {
            if !(await model.store.act(host: key.host, .setTitle(threadId: key.thread, title: next))) {
                actions.failure = "The computer did not rename the thread."
            }
        }
    }
}
