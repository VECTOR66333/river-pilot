import Foundation

/// How soon a request wants its answer, as the desktop ranks decisions.
public enum NeedPriority: Int, CaseIterable, Comparable, Sendable {
    /// Work is stopped until the user answers.
    case p0
    /// It matters soon.
    case p1
    /// The ordinary request.
    case p2
    /// It can wait.
    case p3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String { "P\(rawValue)" }

    /// The host's word for it (`p0`…`p3`), nil for anything else.
    public init?(word: String?) {
        switch word {
        case "p0": self = .p0
        case "p1": self = .p1
        case "p2": self = .p2
        case "p3": self = .p3
        default: return nil
        }
    }
}

/// The pull request a need is about, as `mobile_needs.rs` cuts it.
public struct NeedPullRequest: Codable, Hashable, Sendable {
    public var url: String?
    public var number: Int?
    public var title: String?
    public var state: String?
    public var isDraft: Bool?
    public var checks: String?
    public var reviewDecision: String?
    public var readyToMerge: Bool?

    public init(
        url: String? = nil, number: Int? = nil, title: String? = nil, state: String? = nil, isDraft: Bool? = nil,
        checks: String? = nil, reviewDecision: String? = nil, readyToMerge: Bool? = nil
    ) {
        self.url = url
        self.number = number
        self.title = title
        self.state = state
        self.isDraft = isDraft
        self.checks = checks
        self.reviewDecision = reviewDecision
        self.readyToMerge = readyToMerge
    }

    /// What a card says about it, as pills.
    public var badges: [PullRequestBadge] {
        var badges: [PullRequestBadge] = []
        if isDraft == true { badges.append(PullRequestBadge(tone: .plain, text: "Draft")) }
        switch checks {
        case "passed", "passing": badges.append(PullRequestBadge(tone: .good, text: "Checks passed"))
        case "failed", "failing": badges.append(PullRequestBadge(tone: .bad, text: "Checks failed"))
        case "cancelled": badges.append(PullRequestBadge(tone: .bad, text: "Checks cancelled"))
        case "pending": badges.append(PullRequestBadge(tone: .running, text: "Checks running"))
        default: break
        }
        switch reviewDecision {
        case "APPROVED": badges.append(PullRequestBadge(tone: .good, text: "Approved"))
        case "CHANGES_REQUESTED": badges.append(PullRequestBadge(tone: .bad, text: "Changes requested"))
        case "REVIEW_REQUIRED": badges.append(PullRequestBadge(tone: .plain, text: "Review required"))
        default: break
        }
        return badges
    }
}

/// One row of a host's `needs` reply (`crates/core/src/mobile_needs.rs`).
public struct NeedRow: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// `pr_approval`, `pr_failed`, `pr_blocked`, `pr_pending`, `question`, `approval` or `decision`.
    public var kind: String
    public var title: String
    public var url: String?
    public var threadId: String
    public var threadTitle: String?
    public var since: String?
    public var dismissed: Bool?
    public var version: String?
    /// What its thread declared it as: `decision`, `pr_approval` or `action`.
    public var declaredKind: String?
    /// The approval or question item it stands for.
    public var itemId: String?
    /// What the user is asked to do by hand.
    public var action: String?
    /// The pending question a decision asks.
    public var questionId: String?
    public var blockedOn: String?
    public var context: String?
    public var recommendation: String?
    public var recommendations: [String]?
    public var priority: String?
    /// An action's steps, as Markdown.
    public var body: String?
    public var due: String?
    public var pr: NeedPullRequest?
    /// It is about a memory, which settles on the computer, not with Done.
    public var memory: Bool?

    public init(
        id: String, kind: String, title: String, url: String? = nil, threadId: String, threadTitle: String? = nil,
        since: String? = nil, dismissed: Bool? = nil, version: String? = nil, declaredKind: String? = nil,
        itemId: String? = nil, action: String? = nil, questionId: String? = nil, blockedOn: String? = nil,
        context: String? = nil, recommendation: String? = nil, recommendations: [String]? = nil, priority: String? = nil,
        body: String? = nil, due: String? = nil, pr: NeedPullRequest? = nil, memory: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.url = url
        self.threadId = threadId
        self.threadTitle = threadTitle
        self.since = since
        self.dismissed = dismissed
        self.version = version
        self.declaredKind = declaredKind
        self.itemId = itemId
        self.action = action
        self.questionId = questionId
        self.blockedOn = blockedOn
        self.context = context
        self.recommendation = recommendation
        self.recommendations = recommendations
        self.priority = priority
        self.body = body
        self.due = due
        self.pr = pr
        self.memory = memory
    }

    /// The pull request's address: its own, else the need's.
    public var pullRequestURL: String? {
        [pr?.url, url].compactMap { $0 }.first { !$0.isEmpty }
    }

    /// The item of the snapshot this row describes, when it names one.
    var item: String? { itemId ?? questionId }

    var isPullRequest: Bool {
        kind.hasPrefix("pr_") || (kind != "decision" && (declaredKind == "pr_approval" || pr != nil))
    }
}

/// The `needs` reply.
public struct NeedsReply: Codable, Hashable, Sendable {
    public var needs: [NeedRow]
    public var total: Int?

    public init(needs: [NeedRow] = [], total: Int? = nil) {
        self.needs = needs
        self.total = total
    }

    private enum CodingKeys: String, CodingKey { case needs, total }

    /// A row this build cannot read is left out; the rest still show.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        total = try container.decodeIfPresent(Int.self, forKey: .total)
        let rows = try container.decodeIfPresent([JSONValue].self, forKey: .needs) ?? []
        needs = rows.compactMap { try? $0.decode(NeedRow.self) }
    }
}

/// The inbox's filter chips.
public enum NeedFilter: String, CaseIterable, Identifiable, Sendable {
    case all, questions, approvals, pullRequests, actions

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All"
        case .questions: "Questions"
        case .approvals: "Approvals"
        case .pullRequests: "PRs"
        case .actions: "Actions"
        }
    }
}

/// One open request, from any thread on any paired computer.
public struct InboxNeed: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// A pending question batch, answered on its card.
        case question(Item)
        /// A pending tool approval.
        case approval(Item)
        /// A pull request that waits on the user.
        case pullRequest(NeedRow)
        /// Something the user does by hand, then marks done.
        case action(NeedRow)
        /// A decision with no question to answer here: read it, then open its thread.
        case decision(NeedRow)
    }

    public let hostId: String
    public let hostName: String
    /// The computer is within reach; a request on one that is not shows, and cannot be answered.
    public let online: Bool
    public let threadId: String
    public let threadTitle: String
    public let warpName: String?
    public let warpColor: Int?
    public let priority: NeedPriority
    public let title: String
    /// A decision's situation, or an action's steps, as Markdown.
    public let context: String?
    public let blockedOn: String?
    public let since: Date?
    public let kind: Kind

    public var id: String {
        switch kind {
        case .question(let item), .approval(let item): "\(hostId)/\(threadId)/\(item.id)"
        case .pullRequest(let row), .action(let row), .decision(let row): "\(hostId)/\(threadId)/need:\(row.id)"
        }
    }

    public var threadKey: ThreadKey { ThreadKey(host: hostId, thread: threadId) }

    /// The chip it shows under, besides All.
    public var filter: NeedFilter {
        switch kind {
        case .question, .decision: .questions
        case .approval: .approvals
        case .pullRequest: .pullRequests
        case .action: .actions
        }
    }

    /// The need's row on its host, for one that is not a snapshot item.
    public var row: NeedRow? {
        switch kind {
        case .question, .approval: nil
        case .pullRequest(let row), .action(let row), .decision(let row): row
        }
    }
}

/// Every open request across the paired computers, most pressing first.
///
/// A host's snapshot carries its pending questions and approvals; its
/// `needs` reply adds what is not an item (a pull request to approve, a
/// thing to do by hand, a decision) and says more about the ones that are
/// (a priority, the context). A request ranks as the reference client ranks
/// it: the priority its host gives it, else P0 for an approval, which holds
/// a tool call, P1 for a question, and P2 for the rest. Within a priority
/// the oldest goes first.
public enum NeedsInbox {
    /// `needs` is each host's last `needs` rows, by host ID. `settled` holds
    /// the IDs of requests the user answered here whose host has not said
    /// so yet: they are left out at once.
    public static func rows(
        hosts: [HostState], needs: [String: [NeedRow]] = [:], settled: Set<String> = []
    ) -> [InboxNeed] {
        var rows: [InboxNeed] = []
        for host in hosts {
            guard let snapshot = host.snapshot else { continue }
            let titles = snapshot.titles
            let threads = Dictionary(snapshot.threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let warps = Dictionary(host.warps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let open = (needs[host.id] ?? []).filter { $0.dismissed != true }
            let described = Dictionary(
                open.compactMap { row in row.item.map { ("\(row.threadId)/\($0)", row) } }, uniquingKeysWith: { first, _ in first })

            func need(_ thread: String, _ title: String, _ priority: NeedPriority, since: String?, row: NeedRow?, _ kind: InboxNeed.Kind) -> InboxNeed {
                let warp = threads[thread]?.warp.flatMap { warps[$0] }
                let context = [row?.context, row?.body].compactMap { $0 }.first { !$0.isEmpty }
                return InboxNeed(
                    hostId: host.id, hostName: host.name, online: host.online, threadId: thread,
                    threadTitle: titles[thread] ?? row?.threadTitle ?? "Thread", warpName: warp?.name, warpColor: warp?.color,
                    priority: priority, title: title, context: context,
                    blockedOn: row?.blockedOn.flatMap { $0.isEmpty ? nil : $0 }, since: ISODate.parse(since), kind: kind)
            }

            var items: Set<String> = []
            for item in snapshot.items where item.isPendingRequest && titles[item.threadId] != nil {
                let row = described["\(item.threadId)/\(item.id)"] ?? described["\(item.threadId)/\(item.request?.id ?? item.id)"]
                items.insert("\(item.threadId)/\(item.id)")
                if let request = item.request?.id { items.insert("\(item.threadId)/\(request)") }
                let given = NeedPriority(word: row?.priority)
                if item.kind == .approval {
                    rows.append(need(item.threadId, "Needs your approval", given ?? .p0, since: item.at ?? row?.since, row: row, .approval(item)))
                } else {
                    let asked = item.request?.questions?.first?.question ?? item.text
                    rows.append(need(item.threadId, asked.isEmpty ? row?.title ?? "Question" : asked, given ?? .p1, since: item.at ?? row?.since, row: row, .question(item)))
                }
            }

            for row in open {
                // An item's row is drawn with its item; one whose item the snapshot no longer holds is settled.
                if let item = row.item {
                    if items.contains("\(row.threadId)/\(item)") || row.kind == "approval" || row.kind == "question" { continue }
                }
                if row.kind == "approval" || row.kind == "question" { continue }
                let priority = NeedPriority(word: row.priority) ?? .p2
                let kind: InboxNeed.Kind =
                    if row.isPullRequest {
                        .pullRequest(row)
                    } else if row.action?.isEmpty == false || row.declaredKind == "action" {
                        .action(row)
                    } else {
                        .decision(row)
                    }
                rows.append(need(row.threadId, row.title.isEmpty ? "Needs you" : row.title, priority, since: row.since, row: row, kind))
            }
        }
        return rows.filter { !settled.contains($0.id) }.sorted(by: before)
    }

    /// P0 first; within a priority the oldest first, one with no time last.
    public static func before(_ lhs: InboxNeed, _ rhs: InboxNeed) -> Bool {
        if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
        if lhs.since != rhs.since {
            return (lhs.since ?? .distantFuture) < (rhs.since ?? .distantFuture)
        }
        return lhs.id < rhs.id
    }

    public static func filtered(_ rows: [InboxNeed], by filter: NeedFilter) -> [InboxNeed] {
        filter == .all ? rows : rows.filter { $0.filter == filter }
    }

    /// How many rows each chip holds.
    public static func counts(_ rows: [InboxNeed]) -> [NeedFilter: Int] {
        var counts: [NeedFilter: Int] = [.all: rows.count]
        for row in rows { counts[row.filter, default: 0] += 1 }
        return counts
    }

    /// How many requests are open, for a badge: the pending items of each
    /// snapshot, which holds only what is open, and the rows of `needs`
    /// that are not items. No transcript is read, and nothing is sorted.
    public static func count(hosts: [HostState], needs: [String: [NeedRow]] = [:], settled: Set<String> = []) -> Int {
        if !settled.isEmpty { return rows(hosts: hosts, needs: needs, settled: settled).count }
        var count = 0
        for host in hosts {
            guard let snapshot = host.snapshot else { continue }
            let titles = snapshot.titles
            count += snapshot.items.count { $0.isPendingRequest && titles[$0.threadId] != nil }
            guard let rows = needs[host.id] else { continue }
            count += rows.count { row in
                guard row.dismissed != true, row.kind != "approval", row.kind != "question" else { return false }
                guard let item = row.item else { return true }
                return !snapshot.items.contains { $0.threadId == row.threadId && $0.isPendingRequest && ($0.id == item || $0.request?.id == item) }
            }
        }
        return count
    }

    /// The request to show once the one in focus, `id`, is answered and
    /// leaves the list: the first that followed it in `old` and is still in
    /// `new`, else the nearest before it, else none. While `id` is still
    /// listed it stays in focus.
    public static func advance(from id: String, old: [String], new: [String]) -> String? {
        if new.contains(id) { return id }
        guard let index = old.firstIndex(of: id) else { return new.first }
        let kept = Set(new)
        return old[(index + 1)...].first(where: kept.contains) ?? old[..<index].last(where: kept.contains)
    }

    /// The request `offset` places from `id` in `ids`, nil past either end.
    public static func step(from id: String, by offset: Int, in ids: [String]) -> String? {
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return nil }
        return ids[index + offset]
    }

    /// What Explain sends a thread about its question, as the reference client words it.
    public static func explainPrompt(_ question: String) -> String {
        "Could you briefly clarify the trade-offs for this question before I answer: \"\(question)\"?"
    }
}
