/// The facts a confirmation covers. Rebuild them at submission: a new child,
/// a different open question or a reconnect invalidates the old consent.
public struct PlacementEdit: Equatable, Sendable {
    public let key: ThreadKey
    let title: String
    public let from: Placement
    public let to: Placement
    let generation: Int
    let children: Set<ThreadKey>
    let questions: Set<String>
    let status: ThreadStatus
    let persistent: Bool
    let persistentChildren: Bool
    let unknownChildren: Bool

    public var label: String {
        switch to {
        case .active: "Move to Active"
        case .backlog: "Move to Backlog"
        case .retired: "Retire"
        }
    }

    public var confirmation: String? {
        guard to != .active else { return nil }
        let retiring = to == .retired
        let title = self.title.isEmpty ? "Untitled" : self.title
        var lines = [retiring
            ? "“\(title)” will leave this list. Threads without saved content are permanently deleted. You can restore saved threads on your computer."
            : "“\(title)” will leave Active. You can move it back anytime."]
        if retiring && (status == .waiting || !questions.isEmpty) {
            lines.append("Retiring ends the current turn and skips the open question.")
        }
        if !retiring && status.isBusy { lines.append("Work will continue in Backlog.") }
        if persistent {
            lines.append(retiring ? "Persistence turns off. The thread will stop waking itself." : "This thread will keep waking itself in Backlog.")
        }
        if !children.isEmpty {
            lines.append(retiring ? "Child threads will retire too." : "Child threads will move with it.")
            if !retiring && (persistentChildren || unknownChildren) {
                lines.append("Any persistent child threads will keep waking themselves.")
            }
        }
        return lines.joined(separator: "\n\n")
    }
}

extension ThreadStore {
    /// Index the fleet once, not once per visible row. Only an owner's live
    /// snapshot can authorize an edit. Sidebar replicas can reveal children
    /// whose owner is unavailable, but cannot certify that they are settled.
    public var placementEdits: [ThreadKey: [PlacementEdit]] {
        var rows: [ThreadKey: RiverPilotThread] = [:]
        var live: [ThreadKey: Int] = [:]
        var retiredTitles: [String: [String: String]] = [:]
        var questions: [ThreadKey: Set<String>] = [:]
        for host in hosts {
            guard let snapshot = host.snapshot else { continue }
            let current = hasCurrentSnapshot(host.id) && snapshot.capabilities?.placementEdits == true
            func key(_ id: String) -> ThreadKey { ThreadKey(host: host.id, thread: id) }
            if current { retiredTitles[host.id] = snapshot.retiredTitles }
            for row in snapshot.sidebarThreads ?? [] {
                let owner = ThreadKey(host: row.host, thread: row.id)
                if rows[owner] == nil { rows[owner] = row.thread }
            }
            for thread in snapshot.threads {
                rows[key(thread.id)] = thread
                if current { live[key(thread.id)] = host.syncGeneration }
            }
            for item in snapshot.items where item.kind == .question && item.isPendingRequest {
                questions[key(item.threadId), default: []].insert(item.id)
            }
        }
        let lookup = ParentLookup(keys: rows.keys)
        var children: [ThreadKey: [ThreadKey]] = [:]
        for (key, row) in rows {
            if let id = row.parent, let parent = lookup.resolveParentKey(childHostId: key.host, parentId: id) {
                children[parent, default: []].append(key)
            }
        }
        var result: [ThreadKey: [PlacementEdit]] = [:]
        for (key, generation) in live {
            guard let row = rows[key], row.parent == nil, row.placement != .retired, !moving.contains(key) else { continue }
            var descendants = Set<ThreadKey>()
            var stack = children[key] ?? []
            while let child = stack.popLast() {
                stack += children[child] ?? []
                if live[child] == nil, retiredTitles[child.host]?[child.thread] != nil { continue }
                if rows[child]?.placement != .retired { descendants.insert(child) }
            }
            let unknown = descendants.contains { live[$0] == nil }
            let persistent = descendants.contains { rows[$0]?.persistent != nil }
            func edit(_ to: Placement) -> PlacementEdit {
                PlacementEdit(key: key, title: row.title, from: row.placement, to: to, generation: generation,
                              children: descendants, questions: questions[key] ?? [], status: row.status,
                              persistent: row.persistent != nil, persistentChildren: persistent, unknownChildren: unknown)
            }
            if row.placement == .backlog { result[key] = [edit(.active)] }
            guard row.delegate != true, !descendants.contains(where: { rows[$0]?.delegate == true }) else { continue }
            if row.placement == .active { result[key] = [edit(.backlog)] }
            // The owner settles peer requests on retirement. Only work still
            // on this phone counts as unsent, not the owner's queue or callers.
            guard !row.isRunning, !unknown, !descendants.contains(where: {
                rows[$0]?.delegation != "finished" || rows[$0]?.isRunning == true || rows[$0]?.status == .waiting || questions[$0] != nil
            }), !descendants.union([key]).contains(where: {
                pending[$0]?.isEmpty == false || composers[$0]?.hasUnsentWork == true
            }) else { continue }
            result[key, default: []].append(edit(.retired))
        }
        return result
    }

    public func applyPlacement(_ edit: PlacementEdit) async throws {
        let key = edit.key
        guard placementEdits[key]?.contains(edit) == true else { throw PlacementChanged() }
        moving.insert(key)
        defer {
            moving.remove(key)
            // The reply can beat the change event. Don't offer the same move again on a stale row.
            if hasCurrentSnapshot(key.host), host(key.host)?.thread(key.thread)?.placement == edit.from {
                resync(host: key.host)
            }
        }
        try await performAction(host: key.host, .setPlacement(threadId: key.thread, placement: edit.to))
    }
}

public struct PlacementChanged: Error {}
