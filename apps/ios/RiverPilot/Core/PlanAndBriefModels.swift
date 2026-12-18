import RiverPilotKit

struct PlanSummary: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var state: String?
    var threadId: String?
    var threadTitle: String?
    var summary: String?
    var kind: String?
    var tasks: DocProgress?
    var at: String?
    var revision: Double?
    /// The computer that owns it, when the one that listed it says so.
    var host: String?
}

struct BriefSummary: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var summary: String?
    var threadId: String?
    var threadTitle: String?
    var at: String?
    var revision: Double?
    var host: String?
}

struct PlanDetail: Codable, Hashable {
    var id: String
    var title: String?
    var summary: String?
    var text: String?
    var state: String?
    var threadId: String?
    var threadTitle: String?
    var todos: [PlanTask]?
    var kind: String?
    var revision: Double?
    var at: String?
    /// The revision last built, and so not to be built again.
    var builtRevision: Double?
}

struct PlanTask: Codable, Identifiable, Hashable {
    var id: String
    var content: String
    var status: String?
}

struct BriefDetail: Codable, Hashable {
    var id: String
    var title: String?
    var summary: String?
    var text: String?
    var threadId: String?
    var threadTitle: String?
    /// The page the agent laid out, when the brief is a rich one.
    var html: String?
    var revision: Double?
    var at: String?

    var richHTML: String? { html.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
    var markdown: String? { text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }

    /// A brief as `read_brief` answers, bare or under `brief`.
    static func decode(_ value: JSONValue) throws -> BriefDetail {
        try (value["brief"]?.objectValue == nil ? value : value["brief"] ?? value).decode(BriefDetail.self)
    }
}

/// A document, by the computer that is asked for it.
struct DocRef: Hashable {
    let host: String
    let id: String
}

/// A plan or brief in a list of every computer's: which computer to ask for
/// it, and which owns it. Two paired computers each list the other's.
struct Listed<Doc: Hashable>: Hashable, Identifiable {
    /// The computer that listed it, and is asked for it.
    let host: String
    /// The computer it belongs to: its marks are kept under this one.
    let owner: String
    let doc: Doc
    let documentId: String
    let at: String?

    var id: String { "\(owner)|\(documentId)" }
    var ref: DocRef { DocRef(host: host, id: documentId) }

    /// Every computer's documents as one list, newest first. A document two
    /// computers list shows once, asked of its owner when that one listed it.
    static func merged(
        _ lists: [(host: String, docs: [Doc])], id: (Doc) -> String, owner: (Doc) -> String?, at: (Doc) -> String?
    ) -> [Listed<Doc>] {
        var found: [String: Listed<Doc>] = [:]
        var order: [String] = []
        for (host, docs) in lists {
            for doc in docs {
                let listed = Listed(host: host, owner: owner(doc) ?? host, doc: doc, documentId: id(doc), at: at(doc))
                if let earlier = found[listed.id] {
                    if earlier.host != earlier.owner, listed.host == listed.owner { found[listed.id] = listed }
                } else {
                    found[listed.id] = listed
                    order.append(listed.id)
                }
            }
        }
        return order.compactMap { found[$0] }.sorted { ($0.at ?? "", $1.id) > ($1.at ?? "", $0.id) }
    }
}

extension Listed where Doc == PlanSummary {
    static func merged(_ lists: [(host: String, docs: [PlanSummary])]) -> [Listed<PlanSummary>] {
        merged(lists, id: \.id, owner: \.host, at: \.at)
    }
}

extension Listed where Doc == BriefSummary {
    static func merged(_ lists: [(host: String, docs: [BriefSummary])]) -> [Listed<BriefSummary>] {
        merged(lists, id: \.id, owner: \.host, at: \.at)
    }
}

/// The plans and briefs one computer lists.
struct DocLists: Hashable {
    var plans: [PlanSummary] = []
    var briefs: [BriefSummary] = []

    @MainActor
    static func read(host: String, store: ThreadStore) async throws -> DocLists {
        let plansResult = try await store.call(host: host, "plans")
        let titles = threadTitles(plansResult)
        func title(_ own: String?, _ thread: String?) -> String? { own ?? thread.flatMap { titles[$0] } }
        var lists = DocLists()
        lists.plans = ((try? plansResult.decode([PlanSummary].self)) ?? decodePlans(plansResult))
            .filter { $0.kind == "plan" || $0.kind == nil }
        for i in lists.plans.indices { lists.plans[i].threadTitle = title(lists.plans[i].threadTitle, lists.plans[i].threadId) }
        lists.briefs = decodeBriefs(try await store.call(host: host, "read_brief", args: [:]))
        for i in lists.briefs.indices { lists.briefs[i].threadTitle = title(lists.briefs[i].threadTitle, lists.briefs[i].threadId) }
        return lists
    }

    private static func threadTitles(_ plans: JSONValue) -> [String: String] {
        guard case .object(let obj) = plans else { return [:] }
        if case .array(let threads) = obj["threads"] {
            return Dictionary(threads.compactMap { thread in
                thread["id"]?.stringValue.flatMap { id in thread["title"]?.stringValue.map { (id, $0) } }
            }, uniquingKeysWith: { $1 })
        }
        if case .object(let threads) = obj["threads"] {
            return threads.mapValues { $0.stringValue ?? $0["title"]?.stringValue ?? "" }
        }
        return [:]
    }
}

func decodePlans(_ value: JSONValue) -> [PlanSummary] {
    guard case .array(let items) = value else {
        if case .object(let obj) = value, case .array(let items) = obj["plans"] ?? obj["items"] ?? .null {
            return items.compactMap { decodePlanSummary($0) }
        }
        return []
    }
    return items.compactMap { decodePlanSummary($0) }
}

private func decodePlanSummary(_ value: JSONValue) -> PlanSummary? {
    guard case .object(let obj) = value,
          let id = obj["id"]?.stringValue, obj["trashed"]?.boolValue != true else { return nil }
    let tasks = obj["tasks"]
    return PlanSummary(
        id: id,
        title: obj["title"]?.stringValue ?? obj["name"]?.stringValue ?? "Untitled",
        state: obj["state"]?.stringValue,
        threadId: obj["threadId"]?.stringValue,
        threadTitle: obj["threadTitle"]?.stringValue,
        summary: obj["summary"]?.stringValue ?? obj["overview"]?.stringValue,
        kind: obj["kind"]?.stringValue,
        tasks: tasks?["total"]?.numberValue.map { DocProgress(done: Int(tasks?["done"]?.numberValue ?? 0), total: Int($0)) },
        at: obj["at"]?.stringValue,
        revision: obj["revision"]?.numberValue,
        host: obj["host"]?.stringValue)
}

func decodeBriefs(_ value: JSONValue) -> [BriefSummary] {
    let items: [JSONValue]
    if case .array(let arr) = value {
        items = arr
    } else if case .object(let obj) = value, case .array(let arr) = obj["briefs"] ?? .null {
        items = arr
    } else {
        return []
    }
    return items.compactMap { item -> BriefSummary? in
        guard case .object(let obj) = item,
              let id = obj["id"]?.stringValue, obj["trashed"]?.boolValue != true else { return nil }
        return BriefSummary(
            id: id,
            title: obj["title"]?.stringValue ?? "Untitled",
            summary: obj["summary"]?.stringValue,
            threadId: obj["threadId"]?.stringValue,
            threadTitle: obj["threadTitle"]?.stringValue,
            at: obj["at"]?.stringValue,
            revision: obj["revision"]?.numberValue,
            host: obj["host"]?.stringValue)
    }
}
