import Foundation
import Observation

@MainActor
@Observable
public final class DashboardStore {
    public private(set) var snapshots: [String: MobileDashboard] = [:]
    public private(set) var loading: Set<String> = []
    public private(set) var errors: [String: String] = [:]

    /// The merge asked for each pull request, by URL: shown where it was asked.
    public private(set) var merges: [String: MergeState] = [:]

    public enum MergeState: Equatable, Sendable {
        case merging
        case done(MergeReply)
        case failed(String)
    }

    static let settledLimit = 1000

    public init() {}

    public func snapshot(for host: HostState, store: ThreadStore) -> MobileDashboard? {
        snapshots[host.id]?.visible(in: store, sourceHost: host.id)
    }

    /// The newest copy of each open PR across hosts, unless a host saw it
    /// merged or closed after that copy was checked: the rule the desktop
    /// status board applies to its linked hosts.
    public func pullRequests(store: ThreadStore) -> [HostedPR] {
        var byURL: [String: HostedPR] = [:]
        for host in store.hosts.sorted(by: { $0.id < $1.id }) {
            for pr in snapshot(for: host, store: store)?.prs ?? [] {
                if let previous = byURL[pr.url], (previous.pr.lastCheckedAt ?? "") >= (pr.lastCheckedAt ?? "") { continue }
                byURL[pr.url] = HostedPR(hostId: host.id, pr: pr)
            }
        }
        let settled = Dictionary(snapshots.values.flatMap { $0.settled ?? [] }.map { ($0.url, $0) }, uniquingKeysWith: {
            ($0.lastCheckedAt ?? "") >= ($1.lastCheckedAt ?? "") ? $0 : $1
        })
        return byURL.values
            .filter { settled[$0.pr.url]?.settles($0.pr) != true }
            .sorted { $0.pr.url < $1.pr.url }
    }

    // MARK: - One pull request

    /// The computer that answers for a pull request: its thread's, when this phone reaches it.
    public func host(for hosted: HostedPR, store: ThreadStore) -> HostState? {
        store.host(hosted.threadKey.host) ?? store.host(hosted.hostId)
    }

    /// Why Merge is off, in a few words; nil when it can be asked now.
    public func mergeObstacle(for hosted: HostedPR, store: ThreadStore) -> String? {
        if let obstacle = hosted.pr.mergeObstacle { return obstacle }
        guard let host = host(for: hosted, store: store) else { return "Its computer is not paired with this phone." }
        guard store.connectionState(for: host.id) == .open, host.online else { return "\(host.name) is offline." }
        guard host.snapshot?.capabilities?.mergePr == true else { return "Update River Pilot on \(host.name) to merge from here." }
        return nil
    }

    /// Whether a failed check's log can be asked for now.
    public func canReadLogs(for hosted: HostedPR, store: ThreadStore) -> Bool {
        guard let host = host(for: hosted, store: store) else { return false }
        return store.connectionState(for: host.id) == .open && host.online && host.snapshot?.capabilities?.mergePr == true
    }

    /// A failed check's log (`pr_check_log`).
    public func checkLog(for hosted: HostedPR, check: String, store: ThreadStore) async throws -> String {
        guard let host = host(for: hosted, store: store) else { throw DashboardError.unsupported }
        let reply = try await store.call(
            host: host.id, "pr_check_log",
            args: ["threadId": .string(hosted.pr.threadId), "url": .string(hosted.pr.url), "check": .string(check)])
        guard let log = PullRequestCheckLog.text(from: reply) else { throw DashboardError.unexpectedReply("The computer sent no log.") }
        return log
    }

    /// Asks the pull request's computer to merge it (`merge_pr`). The state is
    /// in `merges` at once, and the answer joins it whether or not the page
    /// that asked is still open.
    public func merge(_ hosted: HostedPR, method: MergeMethod, store: ThreadStore) {
        let url = hosted.pr.url
        guard merges[url] != .merging else { return }
        if let obstacle = mergeObstacle(for: hosted, store: store) {
            merges[url] = .failed(obstacle)
            return
        }
        guard let host = host(for: hosted, store: store) else { return }
        merges[url] = .merging
        Task {
            do {
                let reply = try MergeReply(await store.call(
                    host: host.id, "merge_pr",
                    args: ["url": .string(url), "method": .string(method.rawValue), "threadId": .string(hosted.pr.threadId)]))
                apply(reply.outcome, to: url)
                merges[url] = .done(reply)
                await refresh(store: store)
            } catch {
                merges[url] = .failed(Self.message(error))
            }
        }
    }

    /// Forgets a failed merge, so the sheet opens clean the next time.
    public func clearMergeFailure(_ url: String) {
        if case .failed = merges[url] { merges[url] = nil }
    }

    /// What a merge changed, before any host is asked again: a merged pull
    /// request leaves the open ones, as one a host saw settled does.
    func apply(_ outcome: MergeOutcome, to url: String, at now: Date = Date()) {
        let checked = now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        for (host, var snapshot) in snapshots {
            guard let index = snapshot.prs.firstIndex(where: { $0.url == url }) else { continue }
            switch outcome {
            case .merged:
                snapshot.prs.remove(at: index)
                snapshot.totalPRs = max(0, snapshot.totalPRs - 1)
                snapshot.settled = (snapshot.settled ?? []).filter { $0.url != url } + [SettledPR(url: url, lastCheckedAt: checked)]
            case .queued: snapshot.prs[index].mergeQueue = "queued"
            case .armed: snapshot.prs[index].autoMerge = true
            }
            snapshots[host] = snapshot
        }
    }

    /// What the computer said, without the call's name and host around it.
    public nonisolated static func message(_ error: Error) -> String {
        if case RelayError.hostError(_, _, let message) = error { return message }
        return error.localizedDescription
    }

    /// Seeds a host's dashboard, for tests and previews.
    func seed(_ snapshot: MobileDashboard, host: String) { snapshots[host] = snapshot }

    private var openURLs: Set<String> {
        Set(snapshots.values.flatMap { $0.prs.map(\.url) })
    }

    public func follow(store: ThreadStore) async {
        var previous: RefreshKey?
        var refreshedAt = Date.distantPast
        while !Task.isCancelled {
            let key = RefreshKey(
                connection: store.connection,
                hostConnections: store.hostConnections,
                revision: store.dashboardRevision,
                loading: loading,
                hosts: store.hosts.map { HostRevision(id: $0.id, online: $0.online, generation: $0.syncGeneration) })
            if key != previous || Date().timeIntervalSince(refreshedAt) >= 30 {
                previous = key
                refreshedAt = Date()
                await refresh(store: store)
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private struct RefreshKey: Equatable {
        let connection: ConnectionState
        let hostConnections: [String: ConnectionState]
        let revision: Int
        let loading: Set<String>
        let hosts: [HostRevision]
    }

    private struct HostRevision: Equatable {
        let id: String
        let online: Bool
        let generation: Int
    }

    /// Asks every online host for its dashboard and to settle the open PR
    /// URLs held from all hosts. When an answer lists a URL no host was
    /// asked about, every host is asked once more, so a merge one host saw
    /// retires an open copy another host listed in the same refresh.
    public func refresh(store: ThreadStore) async {
        var asked: Set<String>?
        for _ in 0..<2 {
            let open = openURLs
            if let asked, open.isSubset(of: asked) { return }
            asked = open
            let hosts = store.hosts.filter {
                store.connectionState(for: $0.id) == .open && $0.online && $0.snapshot?.capabilities?.dashboard == true
            }
            guard !hosts.isEmpty else { return }
            let urls = open.sorted()
            let batches = stride(from: 0, to: max(urls.count, 1), by: 1000).map { start in
                Array(urls[start..<min(start + 1000, urls.count)])
            }
            await withTaskGroup(of: Void.self) { group in
                for host in hosts {
                    group.addTask {
                        for batch in batches {
                            guard !Task.isCancelled else { return }
                            await self.refresh(host: host, open: batch, store: store)
                        }
                    }
                }
            }
        }
    }

    private func refresh(host: HostState, open: [String], store: ThreadStore) async {
        guard loading.insert(host.id).inserted else { return }
        defer { loading.remove(host.id) }
        do {
            var result = try await store.dashboard(host: host.id, open: open)
            guard !Task.isCancelled, let current = store.host(host.id), current.syncGeneration == host.syncGeneration else { return }
            let observations = (snapshots[host.id]?.settled ?? []) + (result.settled ?? [])
            var settled = Dictionary(observations.map { ($0.url, $0) }, uniquingKeysWith: {
                ($0.lastCheckedAt ?? "") >= ($1.lastCheckedAt ?? "") ? $0 : $1
            }).values.sorted { $0.url < $1.url }
            if settled.count > Self.settledLimit {
                let listed = openURLs.union(result.prs.map(\.url))
                settled.removeAll { !listed.contains($0.url) }
            }
            result.settled = settled
            snapshots[host.id] = result.visible(in: store, sourceHost: current.id)
            errors[host.id] = nil
        } catch {
            guard !Task.isCancelled else { return }
            errors[host.id] = error.localizedDescription
        }
    }
}

public enum DashboardError: Error, LocalizedError, Equatable {
    case unsupported
    /// A reply that is not what the call answers with.
    case unexpectedReply(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported: "This computer cannot do this yet."
        case .unexpectedReply(let message): message
        }
    }
}
