import Observation
import RiverPilotKit

/// Every computer's plans and briefs, as last listed, for Docs to show at once
/// and Search to look through without asking anyone while the user types. It
/// also keeps the documents read so far, so one opened again shows at once.
@MainActor
@Observable
final class DocumentIndex {
    private var lists: [String: DocLists] = [:]
    private var loading: Set<String> = []
    /// Why a computer's lists could not be read, until it answers.
    private(set) var errors: [String: String] = [:]
    private var plans: [DocRef: PlanDetail] = [:]
    private var briefs: [DocRef: BriefDetail] = [:]
    /// The documents read, oldest first: only the newest are kept.
    @ObservationIgnored private var planOrder: [DocRef] = []
    @ObservationIgnored private var briefOrder: [DocRef] = []
    /// The briefs as Docs last listed them: what a brief's Previous and Next step through.
    var shownBriefs: [DocRef] = []

    /// A rich brief holds a whole page, so only a few are kept.
    static let kept = 24

    /// What the computers the phone still has listed, offline ones too.
    func documents(store: ThreadStore) -> [HostedDocument] {
        store.hosts.flatMap { host in
            (lists[host.id]?.plans ?? []).map { HostedDocument($0, host: host.id) }
                + (lists[host.id]?.briefs ?? []).map { HostedDocument($0, host: host.id) }
        }
    }

    /// The plans of `hosts`, as one list.
    func plans(hosts: [String]) -> [Listed<PlanSummary>] {
        Listed.merged(hosts.compactMap { host in lists[host].map { (host, $0.plans) } })
    }

    /// The briefs of `hosts`, as one list.
    func briefs(hosts: [String]) -> [Listed<BriefSummary>] {
        Listed.merged(hosts.compactMap { host in lists[host].map { (host, $0.briefs) } })
    }

    func brief(_ ref: DocRef) -> Listed<BriefSummary>? {
        briefs(hosts: Array(lists.keys)).first { $0.ref == ref }
            ?? lists[ref.host]?.briefs.first { $0.id == ref.id }.map {
                Listed(host: ref.host, owner: $0.host ?? ref.host, doc: $0, documentId: $0.id, at: $0.at)
            }
    }

    func plan(_ ref: DocRef) -> PlanSummary? { lists[ref.host]?.plans.first { $0.id == ref.id } }

    /// The computer has listed its documents at least once.
    func hasListed(_ host: String) -> Bool { lists[host] != nil }

    /// A computer that never answered is being asked: nothing found yet is not yet nothing.
    var firstLoad: Bool { loading.contains { lists[$0] == nil } }

    /// The computers that can be asked now.
    static func sources(store: ThreadStore) -> [String] {
        store.hosts.filter {
            store.connectionState(for: $0.id) == .open && $0.online && $0.snapshot?.capabilities?.documents == true
        }.map(\.id)
    }

    /// Asks each computer at once; one that does not answer keeps what it listed before.
    func refresh(store: ThreadStore) async {
        await withTaskGroup(of: Void.self) { group in
            for host in Self.sources(store: store) {
                group.addTask { await self.refresh(host: host, store: store) }
            }
        }
    }

    private func refresh(host: String, store: ThreadStore) async {
        guard loading.insert(host).inserted else { return }
        defer { loading.remove(host) }
        do {
            let read = try await DocLists.read(host: host, store: store)
            guard !Task.isCancelled else { return }
            if lists[host] != read { lists[host] = read }
            errors[host] = nil
        } catch {
            guard !Task.isCancelled else { return }
            errors[host] = error.localizedDescription
        }
    }

    // MARK: - Documents read

    func planDetail(_ ref: DocRef) -> PlanDetail? { plans[ref] }
    func briefDetail(_ ref: DocRef) -> BriefDetail? { briefs[ref] }

    /// Reads a plan and keeps it. One already kept stays on screen while this asks again.
    @discardableResult
    func readPlan(_ ref: DocRef, store: ThreadStore) async throws -> PlanDetail {
        let plan = try await store.call(host: ref.host, "plan", args: ["id": .string(ref.id)]).decode(PlanDetail.self)
        if plans[ref] != plan { plans[ref] = plan }
        Self.touch(ref, in: &planOrder).forEach { plans[$0] = nil }
        return plan
    }

    @discardableResult
    func readBrief(_ ref: DocRef, store: ThreadStore) async throws -> BriefDetail {
        let brief = try BriefDetail.decode(try await store.call(host: ref.host, "read_brief", args: ["id": .string(ref.id)]))
        if briefs[ref] != brief { briefs[ref] = brief }
        Self.touch(ref, in: &briefOrder).forEach { briefs[$0] = nil }
        return brief
    }

    /// Moves `ref` to the newest place, and returns what no longer fits.
    private static func touch(_ ref: DocRef, in order: inout [DocRef]) -> [DocRef] {
        order.removeAll { $0 == ref }
        order.append(ref)
        guard order.count > kept else { return [] }
        let dropped = Array(order.prefix(order.count - kept))
        order.removeFirst(dropped.count)
        return dropped
    }
}

extension HostedDocument {
    init(_ plan: PlanSummary, host: String) {
        let completed = plan.state == "completed"
        let steps = plan.tasks.flatMap { $0.total > 0 ? "\($0.done) of \($0.total)" : nil }
        self.init(
            hostId: host, documentId: plan.id, kind: .plan, title: plan.title, summary: plan.summary, threadTitle: plan.threadTitle,
            progress: completed ? "Done" : steps, completed: completed, at: plan.at)
    }

    init(_ brief: BriefSummary, host: String) {
        self.init(
            hostId: host, documentId: brief.id, kind: .brief, title: brief.title, summary: brief.summary, threadTitle: brief.threadTitle,
            at: brief.at)
    }
}
