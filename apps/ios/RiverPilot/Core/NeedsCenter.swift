import Foundation
import Observation
import RiverPilotKit
import SwiftUI
import os

/// What waits on the user across every paired computer, kept for one store:
/// each computer's last `needs` rows, and the requests answered here that
/// their computer has not yet said are settled. The questions and approvals
/// come from the store's snapshots, which are always current; this adds the
/// pull requests, the things to do by hand, and the decisions.
@Observable
final class NeedsCenter {
    private static let log = Logger(subsystem: "ai.river.pilot", category: "needs")
    /// How long an answered request stays hidden while its computer still lists it.
    private static let settledFor: TimeInterval = 60
    private static let centers = NSMapTable<ThreadStore, NeedsCenter>.weakToStrongObjects()

    /// The one center of `store`, made on first use.
    static func of(_ store: ThreadStore) -> NeedsCenter {
        if let center = centers.object(forKey: store) { return center }
        let center = NeedsCenter()
        centers.setObject(center, forKey: store)
        return center
    }

    private(set) var needs: [String: [NeedRow]] = [:]
    private(set) var settled: [String: Date] = [:]
    /// The first `needs` replies are still on their way.
    private(set) var loading = false
    private var asked = false
    private var refreshes = 0

    /// Every open request, most pressing first.
    func rows(store: ThreadStore) -> [InboxNeed] {
        NeedsInbox.rows(hosts: store.hosts, needs: needs, settled: Set(settled.keys))
    }

    /// How many requests are open, for a badge. It reads the snapshots'
    /// open items and the rows kept here: no transcript, no call.
    func count(store: ThreadStore) -> Int {
        NeedsInbox.count(hosts: store.hosts, needs: needs, settled: Set(settled.keys))
    }

    /// What a refresh depends on: a computer coming within reach, a new
    /// snapshot of one, a change in what its threads wait on, or its own word
    /// that its needs changed, which one request taking another's place moves alone.
    static func sources(_ store: ThreadStore) -> [String] {
        let hosts = store.hosts.map { host in
            let open = host.snapshot?.items.count(where: \.isPendingRequest) ?? 0
            let waiting = host.snapshot?.threads.count { $0.status == .waiting } ?? 0
            return "\(host.id)/\(store.hasCurrentSnapshot(host.id))/\(host.syncGeneration)/\(open)/\(waiting)"
        }
        return ["needs/\(store.needsRevision)"] + hosts
    }

    /// Asks every computer within reach what waits on the user. A computer
    /// that does not answer keeps the rows it gave before.
    func refresh(store: ThreadStore) async {
        let hosts = store.hosts.filter { store.hasCurrentSnapshot($0.id) }.map(\.id)
        refreshes += 1
        let refresh = refreshes
        if !asked { loading = true }
        // Every computer is asked at once; one that is slow holds up none of the others' calls.
        let calls = hosts.map { host in
            (host, Task { () -> [NeedRow]? in
                do {
                    return try await store.call(host: host, "needs").decode(NeedsReply.self).needs
                } catch {
                    Self.log.debug("needs of \(host, privacy: .public): \(String(describing: error), privacy: .public)")
                    return nil
                }
            })
        }
        var replies: [String: [NeedRow]] = [:]
        for (host, call) in calls {
            if let rows = await call.value { replies[host] = rows }
        }
        // A later refresh answers for this one.
        guard refresh == refreshes else { return }
        asked = true
        loading = false
        let known = Set(store.hosts.map(\.id))
        needs = needs.filter { known.contains($0.key) }.merging(replies) { _, new in new }
        prune(store: store)
    }

    /// Drops the answered requests their computers no longer list, and the
    /// ones still listed a minute on, which show again.
    private func prune(store: ThreadStore) {
        guard !settled.isEmpty else { return }
        let listed = Set(NeedsInbox.rows(hosts: store.hosts, needs: needs).map(\.id))
        let now = Date()
        settled = settled.filter { listed.contains($0.key) && now.timeIntervalSince($0.value) < Self.settledFor }
    }

    private func settle(_ need: InboxNeed, store: ThreadStore) {
        settled[need.id] = Date()
        Task { await refresh(store: store) }
    }

    // MARK: - Answers

    /// Marks something the user did by hand as done (`complete_need`).
    func complete(_ need: InboxNeed, store: ThreadStore) async throws {
        try await act("complete_need", need, store: store)
    }

    /// Puts a need aside without answering it (`dismiss_need`).
    func dismiss(_ need: InboxNeed, store: ThreadStore) async throws {
        try await act("dismiss_need", need, store: store)
    }

    private func act(_ action: String, _ need: InboxNeed, store: ThreadStore) async throws {
        guard let row = need.row else { return }
        var fields: [String: JSONValue] = ["action": .string(action), "id": .string(need.threadId), "need": .string(row.id)]
        if let version = row.version, !version.isEmpty { fields["version"] = .string(version) }
        _ = try await store.call(host: need.hostId, "act", args: ["action": .object(fields)])
        settle(need, store: store)
    }

    /// Merges the need's pull request on its computer (`merge_pr`), and says
    /// whether it merged now (not queued or armed to merge later).
    @discardableResult
    func merge(_ need: InboxNeed, method: MergeMethod, store: ThreadStore) async throws -> Bool {
        guard let url = need.row?.pullRequestURL else { return false }
        let answer = try await store.call(
            host: need.hostId, "merge_pr",
            args: ["url": .string(url), "threadId": .string(need.threadId), "method": .string(method.rawValue)])
        settle(need, store: store)
        return (try? MergeReply(answer))?.outcome == .merged
    }
}

extension View {
    /// Keeps `store`'s open requests current while this view shows, so a
    /// badge beside the inbox's button counts the pull requests and actions
    /// too. Without it the count is the open questions and approvals.
    func tracksNeeds(_ store: ThreadStore) -> some View {
        task(id: NeedsCenter.sources(store)) { await NeedsCenter.of(store).refresh(store: store) }
    }
}
