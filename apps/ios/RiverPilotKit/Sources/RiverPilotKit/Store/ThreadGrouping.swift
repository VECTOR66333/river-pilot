import Foundation

/// Why a thread wants the user's eyes, from most to least pressing.
public enum Attention: Int, Comparable, Sendable, CaseIterable {
    case waiting, running, unread, idle

    public static func < (lhs: Attention, rhs: Attention) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .waiting: "Waiting"
        case .running: "Running"
        case .unread: "Unread"
        case .idle: "Idle"
        }
    }
}

public struct ThreadRow: Identifiable, Hashable, Sendable {
    public var hostId: String
    public var hostName: String
    public var hostOnline: Bool
    /// The connection is open and the owner has supplied a current snapshot.
    public var live: Bool
    public var thread: RiverPilotThread
    /// For the Needs you list and folding only. A pending approval need not stop the turn.
    public var attention: Attention
    public var alerts: Int
    public var requestCount: Int
    public var childWork: ChildWork?
    public var warpName: String?
    public var resolvedParentKey: ThreadKey??

    public init(
        hostId: String, hostName: String, hostOnline: Bool, thread: RiverPilotThread,
        attention: Attention, live: Bool? = nil, alerts: Int = 0, requestCount: Int = 0, warpName: String? = nil, resolvedParentKey: ThreadKey?? = nil
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.hostOnline = hostOnline
        self.live = live ?? hostOnline
        self.thread = thread
        self.attention = attention
        self.alerts = alerts
        self.requestCount = requestCount
        self.warpName = warpName
        self.resolvedParentKey = resolvedParentKey
    }

    public var id: String { "\(hostId)/\(thread.id)" }
    public var key: ThreadKey { ThreadKey(host: hostId, thread: thread.id) }
}

/// Resolves a child's `parent` ID to its owning `ThreadKey`: same-host always wins;
/// falls back to a cross-host key only when exactly one distinct host holds that thread ID.
struct ParentLookup {
    private let present: Set<ThreadKey>
    private let uniqueByThreadId: [String: ThreadKey]

    init<S: Sequence>(keys: S) where S.Element == ThreadKey {
        var present: Set<ThreadKey> = []
        var unique: [String: ThreadKey] = [:]
        var ambiguous: Set<String> = []
        for key in keys {
            guard present.insert(key).inserted else { continue }
            if ambiguous.contains(key.thread) { continue }
            if let existing = unique[key.thread] {
                if existing != key {
                    unique[key.thread] = nil
                    ambiguous.insert(key.thread)
                }
            } else {
                unique[key.thread] = key
            }
        }
        self.present = present
        self.uniqueByThreadId = unique
    }

    func resolveParentKey(childHostId: String, parentId: String) -> ThreadKey? {
        let sameHost = ThreadKey(host: childHostId, thread: parentId)
        if present.contains(sameHost) { return sameHost }
        return uniqueByThreadId[parentId]
    }
}

public struct WarpSection: Identifiable, Hashable, Sendable {
    public var id: String
    public var hostId: String
    public var warpId: String?
    public var placement: Placement
    public var title: String
    public var color: Int?
    public var rows: [ThreadRow]
}

/// The retired threads the list's foot shows: how many there are in all, and
/// the ones loaded so far by when each was last used.
public struct RetiredArchive: Hashable, Sendable {
    public struct Group: Identifiable, Hashable, Sendable {
        public var heading: String
        public var rows: [ThreadRow]
        public var id: String { heading }
    }

    /// How many more rows each "Load more" shows.
    public static let page = 50
    /// A thread used this recently is not filed under its month.
    static let recent: TimeInterval = 7 * 24 * 60 * 60
    public static let recentHeading = "Last 7 days"
    public static let undatedHeading = "Earlier"

    public var total: Int
    public var groups: [Group]

    public var shown: Int { groups.reduce(0) { $0 + $1.rows.count } }
    public var hasMore: Bool { shown < total }

    public init(total: Int = 0, groups: [Group] = []) {
        self.total = total
        self.groups = groups
    }
}

extension Snapshot {
    public var requestCounts: [String: Int] {
        Dictionary(grouping: items.filter(\.isPendingRequest), by: \.threadId)
            .mapValues { Set($0.map(\.id)).count }
    }
}

public enum ThreadGrouping {
    public static let allHosts = "all"

    public static func isAllHosts(_ hostId: String?) -> Bool { hostId == nil || hostId == "" || hostId == allHosts }

    /// An alert waits on the user as a question does, as on the desktop.
    public static func attention(_ thread: RiverPilotThread, items: [Item], alerts: Int = 0) -> Attention {
        if thread.status == .waiting || alerts > 0 || items.contains(where: { $0.threadId == thread.id && $0.isPendingRequest }) {
            return .waiting
        }
        if thread.status.isBusy || thread.compacting == true { return .running }
        if thread.unread { return .unread }
        return .idle
    }

    /// Search can open a thread outside the selected computer's sidebar.
    public static func familyRow(
        for key: ThreadKey, hosts: [HostState], orderingHost: String?, preferredOrderingHost: String?, liveHosts: Set<String>? = nil
    ) -> ThreadRow? {
        func row(_ display: String?) -> ThreadRow? {
            byWarp(hosts: hosts, orderingHost: display, preferredOrderingHost: preferredOrderingHost, liveHosts: liveHosts)
                .lazy.flatMap(\.rows).first { $0.key == key }
        }
        return row(orderingHost) ?? (isAllHosts(orderingHost) ? nil : row(nil))
    }

    /// Each desktop owns its sidebar order, including positions of replicated threads.
    public static func byWarp(
        hosts: [HostState], orderingHost: String? = nil, placement: Placement? = nil,
        preferredOrderingHost: String? = nil, pairedHostNames: [String: String] = [:], liveHosts: Set<String>? = nil
    ) -> [WarpSection] {
        let owners = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let waitingByOwner = owners.mapValues { $0.snapshot?.requestCounts ?? [:] }
        var directOwned: [ThreadKey: RiverPilotThread] = [:], retiredByOwner: [String: Set<String>] = [:]
        for h in hosts {
            guard let s = h.snapshot else { continue }
            var retired = Set(s.retiredTitles?.keys.map { $0 } ?? [])
            for t in s.threads {
                if t.placement == .retired { retired.insert(t.id) }
                let k = ThreadKey(host: h.id, thread: t.id); if directOwned[k] == nil { directOwned[k] = t }
            }
            for r in s.sidebarThreads ?? [] where r.host == h.id {
                let k = ThreadKey(host: h.id, thread: r.id); if directOwned[k] == nil { directOwned[k] = r.thread }
            }
            retiredByOwner[h.id] = retired
        }
        let unified = isAllHosts(orderingHost)
        let orderedHosts = hosts.filter { $0.snapshot != nil && (unified || $0.id == orderingHost) }.sorted {
            ($0.id == preferredOrderingHost ? 0 : 1, $0.online ? 0 : 1, $0.id)
                < ($1.id == preferredOrderingHost ? 0 : 1, $1.online ? 0 : 1, $1.id)
        }
        // An offline computer sets positions, not the names and colors of shared warps.
        let warpHosts = unified ? orderedHosts.filter(\.hasLiveSnapshot) + orderedHosts.filter { !$0.hasLiveSnapshot } : orderedHosts
        let warpsById = Dictionary((warpHosts + hosts.sorted { $0.id < $1.id }).flatMap(\.warps).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [ThreadRow] = []
        var displays: [ThreadKey: HostState] = [:]
        for host in orderedHosts {
            guard let snapshot = host.snapshot else { continue }
            var entries: [(host: String, name: String?, thread: RiverPilotThread)]
            if let sidebar = snapshot.sidebarThreads, placement != .retired {
                entries = sidebar.map { ($0.host, $0.hostName, $0.thread) }
            } else {
                entries = snapshot.threads.map { (host.id, nil, $0) }
            }
            // The first desktop showing a thread owns its position, even on a direct connection to the owner.
            entries.sort {
                ($0.thread.position ?? .max, $0.thread.id, $0.host) < ($1.thread.position ?? .max, $1.thread.id, $1.host)
            }
            for (ownerId, name, raw) in entries {
                let key = ThreadKey(host: ownerId, thread: raw.id)
                if displays[key] != nil { continue }
                if unified, ownerId != host.id, retiredByOwner[ownerId]?.contains(raw.id) == true { continue }
                let owner = owners[ownerId]
                // Don't reserve an old slot after the owner deletes a row or moves it
                // to a different list. A moved row will arrive with the owner's rows.
                if unified, !host.online, owner?.hasLiveSnapshot == true, directOwned[key]?.placement != raw.placement { continue }
                var thread = directOwned[key] ?? raw
                thread.position = raw.position
                if !unified {
                    thread.placement = raw.placement
                    thread.warp = raw.warp
                    thread.parent = raw.parent
                    thread.role = raw.role
                    thread.delegation = raw.delegation
                }
                guard thread.placement != .retired || placement == .retired else { continue }
                let hostName = ThreadHostAvailability.cleanHostDisplayName(owner?.name)
                    ?? ThreadHostAvailability.cleanHostDisplayName(pairedHostNames[ownerId])
                    ?? ThreadHostAvailability.cleanHostDisplayName(name)
                    ?? ThreadHostAvailability.ownerHostName(hostId: ownerId, threadId: thread.id, hosts: hosts, pairedName: pairedHostNames[ownerId]) ?? ""
                displays[key] = host
                let alerts = owner?.snapshot?.alerts[thread.id] ?? 0
                let requests = waitingByOwner[ownerId]?[thread.id] ?? 0
                rows.append(ThreadRow(
                    hostId: ownerId, hostName: hostName, hostOnline: owner?.online == true, thread: thread,
                    attention: requests > 0 ? .waiting : attention(thread, items: [], alerts: alerts),
                    live: liveHosts?.contains(ownerId) ?? (owner?.online == true && owner?.error == nil && owner?.hubCopy == false),
                    alerts: alerts, requestCount: requests,
                    warpName: thread.warp.flatMap { warpsById[$0]?.name }))
            }
        }

        // The saved keys supply positions, never rows. Append new arrivals in their current order.
        let display = unified ? preferredOrderingHost : orderingHost
        if placement != .retired, let display, let order = owners[display]?.savedOrder, !order.isEmpty {
            var remaining = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
            let placed = order.compactMap { position -> ThreadRow? in
                guard position.dormant != true, remaining[position.key]?.thread.placement == position.placement else { return nil }
                return remaining.removeValue(forKey: position.key)
            }
            rows = placed + rows.filter { remaining[$0.key] != nil }
        }

        // threadTree.ts builds families before threadSegments looks at warps. Only a root sets a block's position.
        var ordered = families(rows).filter { placement == nil || $0[0].thread.placement == placement }
        if placement == .retired {
            func latest(_ family: [ThreadRow]) -> String { family.compactMap(\.thread.lastUsedAt).max() ?? "" }
            ordered.sort { latest($0) > latest($1) }
        } else if placement == nil {
            ordered.sort { $0[0].thread.placement == .active && $1[0].thread.placement != .active }
        }
        var result: [WarpSection] = []
        var blocks: [String: Int] = [:]
        for family in ordered {
            let root = family[0]
            guard let host = displays[root.key] else { continue }
            let place = root.thread.placement
            let warp = root.thread.warp.flatMap { warpsById[$0] }
            if place == .active {
                if let warp {
                    if let index = blocks[warp.id] {
                        result[index].rows.append(contentsOf: family)
                        continue
                    }
                    blocks[warp.id] = result.count
                } else if let last = result.indices.last, result[last].warpId == nil {
                    result[last].rows.append(contentsOf: family)
                    continue
                }
            }
            let scope = unified ? allHosts : host.id
            let id: String
            if place == .active, let warp {
                id = unified ? "warp/\(warp.id)" : warp.id
            } else {
                id = unified ? "loose/\(root.id)" : root.thread.id
            }
            var editor = host
            if unified, let warp {
                let candidates = [host, owners[root.hostId]].compactMap { $0 } + warpHosts
                editor = candidates.first { h in
                    h.hasCurrentSnapshot && h.snapshot?.capabilities?.warpEdits == true && h.warps.contains { $0.id == warp.id }
                } ?? warpHosts.first { h in h.warps.contains { $0.id == warp.id } } ?? host
            }
            result.append(WarpSection(
                id: "\(scope)/\(place.rawValue)/\(id)", hostId: editor.id, warpId: warp?.id,
                placement: place, title: warp?.name ?? "Threads", color: warp?.color, rows: family))
        }
        return result
    }

    private static func families(_ rows: [ThreadRow]) -> [[ThreadRow]] {
        let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        let lookup = ParentLookup(keys: byKey.keys)
        func parent(_ row: ThreadRow, followAuthors: Bool) -> ThreadRow? {
            let thread = row.thread
            guard let id = followAuthors && thread.role?.kind == "reviewer" ? thread.role?.author : thread.parent,
                let key = lookup.resolveParentKey(childHostId: row.hostId, parentId: id) else { return nil }
            return byKey[key]
        }
        func nestsUnder(_ row: ThreadRow) -> ThreadKey? {
            // Only reviewer nesting follows author links when checking for cycles.
            let reviewer = row.thread.parent == nil && row.thread.placement != .retired
            guard let above = parent(row, followAuthors: reviewer), above.thread.warp == row.thread.warp,
                above.thread.placement == row.thread.placement || (row.thread.parent != nil && row.thread.delegation == "finished")
            else { return nil }
            var seen: Set<ThreadKey> = [row.key]
            var ancestor: ThreadRow? = above
            while let current = ancestor {
                guard seen.insert(current.key).inserted else { return nil }
                ancestor = parent(current, followAuthors: reviewer)
            }
            return above.key
        }
        var children: [ThreadKey?: [ThreadRow]] = [:]
        for var row in rows {
            let key = nestsUnder(row)
            row.resolvedParentKey = .some(key)
            children[key, default: []].append(row)
        }
        return (children[nil] ?? []).map { root in
            var pending = [root]
            var family: [ThreadRow] = []
            while let member = pending.popLast() {
                family.append(member)
                pending.append(contentsOf: (children[member.key] ?? []).reversed())
            }
            return family.withChildWork()
        }
    }

    /// How many retired threads the shown computers keep. Cheap enough to
    /// run while the archive is closed: it sorts and parses nothing.
    public static func retiredCount(hosts: [HostState], orderingHost: String? = nil) -> Int {
        let unified = isAllHosts(orderingHost)
        var count = 0
        for host in hosts where unified || host.id == orderingHost {
            guard let snapshot = host.snapshot else { continue }
            let titles = snapshot.retiredTitles ?? [:]
            count += titles.count
            for thread in snapshot.threads where thread.placement == .retired && titles[thread.id] == nil { count += 1 }
        }
        return count
    }

    /// The retired threads of the shown computers, the latest used first, at
    /// most `limit` of them, under a heading for when each was last used. A
    /// host sends a read, idle retired thread as its title alone
    /// (`Snapshot.retiredTitles`), with no date: those come last, by title,
    /// under "Earlier".
    public static func retired(
        hosts: [HostState], orderingHost: String? = nil, limit: Int = RetiredArchive.page,
        now: Date = Date(), calendar: Calendar = .current, pairedHostNames: [String: String] = [:]
    ) -> RetiredArchive {
        let unified = isAllHosts(orderingHost)
        let total = retiredCount(hosts: hosts, orderingHost: orderingHost)
        guard total > 0, limit > 0 else { return RetiredArchive(total: total, groups: []) }
        var dated: [(row: ThreadRow, used: Date)] = []
        var undated: [ThreadRow] = []
        for host in hosts where unified || host.id == orderingHost {
            guard let snapshot = host.snapshot else { continue }
            let name = ThreadHostAvailability.cleanHostDisplayName(host.name)
                ?? ThreadHostAvailability.cleanHostDisplayName(pairedHostNames[host.id]) ?? ""
            let requests = snapshot.requestCounts
            func row(_ thread: RiverPilotThread) -> ThreadRow {
                ThreadRow(
                    hostId: host.id, hostName: name, hostOnline: host.online, thread: thread, attention: .idle,
                    alerts: snapshot.alerts[thread.id] ?? 0, requestCount: requests[thread.id] ?? 0, resolvedParentKey: .some(nil))
            }
            var full: Set<String> = []
            for thread in snapshot.threads where thread.placement == .retired {
                full.insert(thread.id)
                if let used = thread.lastUsed { dated.append((row(thread), used)) } else { undated.append(row(thread)) }
            }
            for (id, title) in snapshot.retiredTitles ?? [:] where !full.contains(id) {
                undated.append(row(RiverPilotThread(id: id, title: title, placement: .retired)))
            }
        }
        dated.sort { ($1.used, $0.row.id) < ($0.used, $1.row.id) }
        var groups: [RetiredArchive.Group] = []
        func add(_ row: ThreadRow, under heading: String) {
            if let last = groups.indices.last, groups[last].heading == heading { groups[last].rows.append(row) }
            else { groups.append(RetiredArchive.Group(heading: heading, rows: [row])) }
        }
        let month = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
            .month(.wide).year()
        for entry in dated.prefix(limit) {
            let recent = now.timeIntervalSince(entry.used) <= RetiredArchive.recent
            add(entry.row, under: recent ? RetiredArchive.recentHeading : entry.used.formatted(month))
        }
        let room = limit - dated.count
        if room > 0, !undated.isEmpty {
            undated.sort { ($0.thread.title, $0.id) < ($1.thread.title, $1.id) }
            for row in undated.prefix(room) { add(row, under: RetiredArchive.undatedHeading) }
        }
        return RetiredArchive(total: total, groups: groups)
    }

    /// One offline computer among several, as the list's header says it:
    /// who, for how long, and how many of its threads the phone still shows.
    public static func offlineLine(name: String?, since: Date?, cached: Int, now: Date) -> String {
        var parts = ["\(cleanName(name) ?? "A computer") offline"]
        // A computer the phone never reached has no time to give.
        if let since, since > .distantPast, since <= now { parts.append(timeAgo(since: since, now: now)) }
        if cached > 0 { parts.append("\(cached) cached") }
        return parts.joined(separator: " · ")
    }

    private static func cleanName(_ raw: String?) -> String? { ThreadHostAvailability.cleanHostDisplayName(raw) }

    public static func timeAgo(since: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(since) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)h ago" : "\(hours / 24)d ago"
    }
}

/// Resolves whether a thread's owning host is unpaired and extracts a safe display name for it.
public enum ThreadHostAvailability {
    /// Whether `hostId` belongs to a computer not paired with (and not advertised to) this phone.
    ///
    /// A host present in `hosts` (online, syncing, or cached) or in `pairedHostIds` is known/paired,
    /// never unpaired: while a paired host is temporarily offline or reconnecting, callers keep the
    /// waiting/offline state instead of claiming it is not paired. When `pairedHostIds` is empty
    /// (single-relay test harnesses), a missing host is treated as unpaired only once the relay is
    /// open and another host has delivered its snapshot.
    public static func isUnpairedHost(
        hostId: String,
        hosts: [HostState],
        pairedHostIds: Set<String>,
        connection: ConnectionState
    ) -> Bool {
        if hosts.contains(where: { $0.id == hostId }) { return false }
        if pairedHostIds.contains(hostId) { return false }
        if !pairedHostIds.isEmpty { return true }
        return connection == .open && hosts.contains { $0.online && $0.snapshot != nil }
    }

    /// Display name for `hostId` from live host state, a saved pairing, or optional sidebar host
    /// metadata (`SidebarThread.hostName`, which current daemons do not yet emit), sanitized for
    /// display. Returns `nil` when only a raw host ID is known so callers fall back to "another
    /// computer" rather than exposing a UUID.
    public static func cleanHostDisplayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let sanitized = AnyPairingLink.sanitizedPromptName(raw)
        return sanitized.isEmpty || UUID(uuidString: sanitized) != nil ? nil : sanitized
    }

    public static func ownerHostName(
        hostId: String,
        threadId: String? = nil,
        hosts: [HostState],
        pairedName: String? = nil
    ) -> String? {
        func clean(_ raw: String?) -> String? { cleanHostDisplayName(raw) }
        if let name = clean(hosts.first(where: { $0.id == hostId })?.name) { return name }
        if let name = clean(pairedName) { return name }
        if let threadId {
            for host in hosts {
                if let row = host.snapshot?.sidebarThreads?.first(where: { $0.id == threadId && $0.host == hostId }),
                    let name = clean(row.hostName)
                {
                    return name
                }
            }
        }
        for host in hosts {
            if let rows = host.snapshot?.sidebarThreads {
                for row in rows where row.host == hostId {
                    if let name = clean(row.hostName) { return name }
                }
            }
        }
        return nil
    }

    /// Title for `threadId` from any known host's snapshot or sidebar rows.
    public static func threadTitle(threadId: String, hosts: [HostState]) -> String? {
        for host in hosts {
            if let title = host.snapshot?.titles[threadId], !title.isEmpty { return title }
            if let title = host.snapshot?.sidebarThreads?.first(where: { $0.id == threadId })?.title, !title.isEmpty {
                return title
            }
        }
        return nil
    }
}

/// Confirmation and result summaries for Stop All and Resume across one or multiple computers.
public enum StopAllReport {
    private static func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
    private static func sanitizeFailure(_ raw: String, hosts: [HostState], pairedHostNames: [String: String]) -> (isThread: Bool, text: String) {
        if let idx = raw.firstIndex(of: ":") {
            let head = String(raw[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(raw[raw.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if UUID(uuidString: head) != nil {
                let knownHost = pairedHostNames[head] != nil || hosts.contains { $0.id == head || linkedHostIds(for: $0).contains(head) }
                if knownHost {
                    let label = ThreadHostAvailability.ownerHostName(hostId: head, hosts: hosts, pairedName: pairedHostNames[head]) ?? "Another computer"
                    return (false, "\(label): \(rest)")
                }
                return (true, "A thread: \(rest)")
            }
            if let clean = ThreadHostAvailability.cleanHostDisplayName(head) { return (false, "\(clean): \(rest)") }
        }
        let clean = AnyPairingLink.sanitizedPromptName(raw)
        return (false, clean.isEmpty ? "Unknown error" : clean)
    }
    private static func missed(_ failures: [String], hosts: [HostState] = [], pairedHostNames: [String: String] = [:]) -> String {
        guard !failures.isEmpty else { return "" }
        let items = failures.map { sanitizeFailure($0, hosts: hosts, pairedHostNames: pairedHostNames) }
        let hostErrs = items.filter { !$0.isThread }.map(\.text), threadErrs = items.filter(\.isThread).map(\.text)
        return (hostErrs.isEmpty ? "" : " \(count(hostErrs.count, "computer error", "computer errors")): \(hostErrs.joined(separator: "; ")).")
            + (threadErrs.isEmpty ? "" : " \(count(threadErrs.count, "thread error", "thread errors")): \(threadErrs.joined(separator: "; ")).")
    }
    private static func isDirect(_ hostId: String, directHostIds: Set<String>?) -> Bool { directHostIds?.contains(hostId) ?? true }
    public static func linkedHostIds(for host: HostState, directHostIds: Set<String>? = nil) -> Set<String> {
        isDirect(host.id, directHostIds: directHostIds) ? Set((host.snapshot?.sidebarThreads ?? []).map(\.host)).subtracting([host.id]) : []
    }
    public static func pickerLabel(
        host: HostState, allHosts: [HostState], pairedHostNames: [String: String] = [:], directHostIds: Set<String>? = nil
    ) -> String {
        let base = ThreadHostAvailability.cleanHostDisplayName(host.name) ?? ThreadHostAvailability.cleanHostDisplayName(pairedHostNames[host.id]) ?? "A computer"
        let linked = linkedHostIds(for: host, directHostIds: directHostIds).sorted()
        guard !linked.isEmpty else { return base }
        let names = linked.compactMap { ThreadHostAvailability.ownerHostName(hostId: $0, hosts: allHosts, pairedName: pairedHostNames[$0]) }
        return names.count == linked.count && names.count <= 2 ? "\(base) (+ \(names.joined(separator: ", ")))" : "\(base) and linked computers"
    }
    public static func counts(
        for targets: [HostState], allHosts: [HostState], directHostIds: Set<String>? = nil
    ) -> (running: Int, queued: Int) {
        let directTargets = targets.filter { isDirect($0.id, directHostIds: directHostIds) }
        let coveredIds = Set(targets.flatMap { Array(linkedHostIds(for: $0, directHostIds: directHostIds)) + [$0.id] })
        let known = allHosts.filter { coveredIds.contains($0.id) && $0.snapshot != nil }, knownIds = Set(known.map(\.id))
        let runningKnown = known.reduce(0) { $0 + ($1.snapshot?.threads.filter(\.isRunning).count ?? 0) }
        var seen: Set<ThreadKey> = [], runningLinked = 0
        for r in directTargets.flatMap({ $0.snapshot?.sidebarThreads ?? [] }) where !knownIds.contains(r.host) {
            if seen.insert(ThreadKey(host: r.host, thread: r.id)).inserted, r.status.isBusy { runningLinked += 1 }
        }
        return (runningKnown + runningLinked, known.reduce(0) { $0 + ($1.snapshot?.queued.count ?? 0) })
    }
    public static func confirmation(host: String, running: Int, queued: Int, includesLinked: Bool = true) -> String {
        let scope = includesLinked ? "\(host) and the hosts linked to it" : host
        return ["Every running turn on \(scope) stops, and its persistent threads stop ticking.",
                "\(count(running, "turn is", "turns are")) running on \(host) now.",
                queued > 0 ? "\(count(queued, "queued message stays", "queued messages stay")) queued." : nil,
                "Resume stopped threads brings them back."].compactMap { $0 }.joined(separator: " ")
    }
    public static func confirmation(
        hosts: [HostState], allHosts: [HostState]? = nil, pairedHostNames: [String: String] = [:], directHostIds: Set<String>? = nil
    ) -> String {
        let pool = allHosts ?? hosts, (running, queued) = counts(for: hosts, allHosts: pool, directHostIds: directHostIds)
        if hosts.count == 1 {
            return confirmation(
                host: pickerLabel(host: hosts[0], allHosts: pool, pairedHostNames: pairedHostNames, directHostIds: directHostIds),
                running: running, queued: queued, includesLinked: isDirect(hosts[0].id, directHostIds: directHostIds))
        }
        return ["Every running turn on all \(hosts.count) computers stops, and their persistent threads stop ticking.",
                "\(count(running, "turn is", "turns are")) running now.",
                queued > 0 ? "\(count(queued, "queued message stays", "queued messages stay")) queued." : nil,
                "Resume stopped threads brings them back."].compactMap { $0 }.joined(separator: " ")
    }
    public static func stopped(_ r: StoppedAll, hosts: [HostState] = [], pairedHostNames: [String: String] = [:]) -> String {
        let total = r.stopped + r.paused
        let suffix = missed(r.failures, hosts: hosts, pairedHostNames: pairedHostNames)
        if total == 0 {
            return suffix.isEmpty ? "Nothing is running." : "Couldn't confirm Stop all.\(suffix)"
        }
        return "Stopped \(count(total, "thread", "threads")). Resume stopped threads brings them back.\(suffix)"
    }
    public static func stoppedAll(succeeded: Int, result: StoppedAll, hosts: [HostState] = [], pairedHostNames: [String: String] = [:]) -> String { succeeded == 0 ? "Could not stop threads: \(result.failures.map { sanitizeFailure($0, hosts: hosts, pairedHostNames: pairedHostNames).text }.joined(separator: "; "))." : stopped(result, hosts: hosts, pairedHostNames: pairedHostNames) }
    public static func resumed(_ r: ResumedAll, hosts: [HostState] = [], pairedHostNames: [String: String] = [:]) -> String {
        let suffix = missed(r.failures, hosts: hosts, pairedHostNames: pairedHostNames)
        if r.resumed == 0 {
            return suffix.isEmpty ? "Nothing was stopped by Stop all." : "Couldn't confirm Resume.\(suffix)"
        }
        return "Resumed \(count(r.resumed, "thread", "threads")).\(suffix)"
    }
    public static func resumedAll(succeeded: Int, result: ResumedAll, hosts: [HostState] = [], pairedHostNames: [String: String] = [:]) -> String { succeeded == 0 ? "Could not resume threads: \(result.failures.map { sanitizeFailure($0, hosts: hosts, pairedHostNames: pairedHostNames).text }.joined(separator: "; "))." : resumed(result, hosts: hosts, pairedHostNames: pairedHostNames) }
}

/// A message the phone sent that the host has not yet echoed back.
public struct PendingSend: Identifiable, Hashable, Sendable, Codable {
    public var item: Item
    public var error: String?
    /// The command that carries the send to a host that lists `commands`,
    /// kept in the `Outbox` until the host answers it.
    public var command: SendCommand?
    /// Its command went to the host at least once, so its outcome may be
    /// unknown.
    public var attempted = false
    /// An earlier build sent this command as `queue` before this build saw
    /// it. Its command goes again exactly as it went then, so a host that
    /// matches receipts exactly answers it; a host that steers every phone
    /// send steers it all the same. Every other send steers.
    public var sentAsQueue = false
    /// How it joins a running turn: at once, or once the turn ends.
    public var delivery = SendDelivery.steer
    public var id: String { item.id }

    public init(item: Item, error: String? = nil, command: SendCommand? = nil, delivery: SendDelivery = .steer) {
        self.item = item
        self.error = error
        self.command = command
        self.delivery = delivery
    }

    private enum CodingKeys: String, CodingKey {
        case item, error, command, attempted, delivery
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        item = try container.decode(Item.self, forKey: .item)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        command = try container.decodeIfPresent(SendCommand.self, forKey: .command)
        attempted = try container.decodeIfPresent(Bool.self, forKey: .attempted) ?? false
        let delivery = try container.decodeIfPresent(String.self, forKey: .delivery)
        self.delivery = delivery == SendDelivery.afterTurn.rawValue ? .afterTurn : .steer
        sentAsQueue = command != nil && attempted && delivery != "steer" && self.delivery == .steer
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(item, forKey: .item)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encodeIfPresent(command, forKey: .command)
        try container.encode(attempted, forKey: .attempted)
        try container.encode(delivery == .afterTurn ? delivery.rawValue : sentAsQueue ? "queue" : "steer", forKey: .delivery)
    }
}

/// A send's command: an id the phone made and when the user asked. Every
/// repeat carries the same one, so the host runs the send once.
public struct SendCommand: Codable, Hashable, Sendable {
    public var id: String
    public var at: Date

    /// How long the host accepts a command after `at`.
    public static let lifetime: TimeInterval = 24 * 60 * 60
    /// How a host's receipt answers a repeat of a command it is still running (`core/src/receipts.rs`).
    static let stillInProgress = "command still in progress"
}

extension PendingSend {
    /// Drops sends the transcript or queue now carries.
    public static func undelivered(_ pending: [PendingSend], items: [Item], queued: [QueuedMessage]) -> [PendingSend] {
        guard !pending.isEmpty else { return pending }
        let received = Set(items.map(\.id))
        let enqueued = Set(queued.map(\.id))
        let remaining = pending.filter { !received.contains($0.item.id) && !enqueued.contains($0.item.id) }
        return remaining.count == pending.count ? pending : remaining
    }
}
