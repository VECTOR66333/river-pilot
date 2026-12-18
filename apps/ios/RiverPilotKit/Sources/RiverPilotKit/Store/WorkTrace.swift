import Foundation

/// One step of a run of work, as the conversation shows it once the run is
/// opened in place.
public enum WorkStep: Hashable, Sendable, Identifiable {
    case reasoning(Item)
    /// Reads and searches in a row, folded to one line.
    case exploration(id: String, items: [Item])
    /// An `edit_file` or `write_file` call, shown as its diff.
    case edit(Item)
    /// A shell command, shown as its card.
    case shell(Item)
    case tool(Item)
    /// Anything said during the work: a message from another thread, or the agent's own aside.
    case message(Item)

    public var id: String {
        switch self {
        case .reasoning(let item), .edit(let item), .shell(let item), .tool(let item), .message(let item): item.id
        case .exploration(let id, _): "explore-\(id)"
        }
    }

    /// How many items of the run the step stands for.
    public var events: Int {
        if case .exploration(_, let items) = self { return items.count }
        return 1
    }

    /// The steps of `items`, in order. Two or more reads and searches in a row become one exploration.
    public static func steps(_ items: [Item]) -> [WorkStep] {
        var steps: [WorkStep] = []
        var exploring: [Item] = []
        func close() {
            if exploring.count > 1, let first = exploring.first {
                steps.append(.exploration(id: first.id, items: exploring))
            } else {
                steps.append(contentsOf: exploring.map { .tool($0) })
            }
            exploring = []
        }
        for item in items {
            guard item.kind == .tool, let tool = item.tool else {
                close()
                steps.append(item.kind == .reasoning ? .reasoning(item) : item.kind == .tool ? .tool(item) : .message(item))
                continue
            }
            switch ToolKind(tool.name) {
            case .read, .search, .web: exploring.append(item)
            case .edit:
                close()
                steps.append(.edit(item))
            case .command where tool.name != "code_execution":
                close()
                steps.append(.shell(item))
            default:
                close()
                steps.append(.tool(item))
            }
        }
        close()
        return steps
    }

    /// "Explored 4 files · 2 searches"
    public static func explorationLabel(_ items: [Item], active: Bool) -> String {
        var files: Set<String> = []
        var searches = 0
        for item in items {
            guard let tool = item.tool else { continue }
            if ToolKind(tool.name) == .read {
                files.insert(ToolSummary.arguments(tool.arguments)["path"]?.stringValue ?? item.id)
            } else {
                searches += 1
            }
        }
        let parts = [
            files.isEmpty ? nil : "\(files.count) \(files.count == 1 ? "file" : "files")",
            searches == 0 ? nil : "\(searches) \(searches == 1 ? "search" : "searches")",
        ].compactMap { $0 }
        return "\(active ? "Exploring" : "Explored") \(parts.joined(separator: " · "))"
    }
}

/// A plan or brief a run of work wrote, for the card under it.
public struct WorkArtifact: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        case plan, brief
    }

    /// The tool call that wrote it.
    public let id: String
    public let kind: Kind
    /// The title the call gave it; empty for an update that named none.
    public let title: String
    public let summary: String
    /// The document's own ID: the one the call's result gives, else the one an update named.
    public let document: String?

    /// The plans and briefs the finished calls of `items` wrote, each once, as its last call left it.
    public static func found(in items: [Item]) -> [WorkArtifact] {
        var artifacts: [WorkArtifact] = []
        for item in items where item.kind == .tool && item.state != .running && item.state != .pending {
            guard let tool = item.tool else { continue }
            let kind: Kind
            switch tool.name {
            case "create_plan", "update_plan": kind = .plan
            case "create_brief", "update_brief": kind = .brief
            default: continue
            }
            let a = ToolSummary.arguments(tool.arguments)
            // The call's result is the document as saved: its ID, title and summary.
            let saved = tool.output.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }?.objectValue ?? [:]
            func str(_ keys: String..., in values: [String: JSONValue]) -> String {
                keys.lazy.compactMap { values[$0]?.stringValue }.first { !$0.isEmpty } ?? ""
            }
            // Only an update names its document; a create's `plan` is the plan's text.
            let named = tool.name.hasPrefix("create_") ? "" : str("id", in: a)
            let document = [str("id", in: saved), named].first { !$0.isEmpty }
            let title = [str("name", "title", in: a), str("title", in: saved)].first { !$0.isEmpty } ?? ""
            let artifact = WorkArtifact(
                id: item.id, kind: kind, title: title,
                summary: [str("overview", "summary", in: a), str("summary", in: saved)].first { !$0.isEmpty } ?? "", document: document)
            // A later call on the same document replaces the earlier card. Two
            // calls that both name a document are the same only by it; a title
            // decides only where one of them names none.
            if let same = artifacts.firstIndex(where: {
                guard $0.kind == kind else { return false }
                if let one = $0.document, let other = artifact.document { return one == other }
                return !artifact.title.isEmpty && $0.title == artifact.title
            }) {
                let earlier = artifacts.remove(at: same)
                artifacts.append(
                    WorkArtifact(
                        id: artifact.id, kind: kind, title: artifact.title.isEmpty ? earlier.title : artifact.title,
                        summary: artifact.summary.isEmpty ? earlier.summary : artifact.summary, document: artifact.document ?? earlier.document))
            } else {
                artifacts.append(artifact)
            }
        }
        return artifacts
    }
}

/// What a finished turn took, for the line under its last message.
public struct TurnTotals: Hashable, Sendable {
    public let startedAt: String?
    public let endedAt: String?
    public let tools: Int

    public var duration: TimeInterval? {
        guard let start = ISODate.parse(startedAt), let end = ISODate.parse(endedAt), end >= start else { return nil }
        return end.timeIntervalSince(start)
    }

    /// "3 min · 14 tool calls"; nil when neither is known.
    public var label: String? {
        let parts = [
            duration.map { WorkSummary.length($0) },
            tools == 0 ? nil : "\(tools) tool \(tools == 1 ? "call" : "calls")",
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The totals of each finished turn that did work, by the entry they go
    /// under: the turn's last entry. A turn runs from one of the user's own
    /// messages to the next; the last one counts only once the thread is
    /// not `running`. No date is parsed here.
    public static func footers(entries: some Sequence<TranscriptEntry>, work: [String: Item], running: Bool) -> [String: TurnTotals] {
        var footers: [String: TurnTotals] = [:]
        var open = false
        var start: String?
        var end: String?
        var tools = 0
        var last: String?
        var lastIsReply = false
        func close() {
            if open, tools > 0, lastIsReply, let last { footers[last] = TurnTotals(startedAt: start, endedAt: end, tools: tools) }
        }
        for entry in entries {
            switch entry {
            case .item(let item) where item.isOwnPrompt:
                close()
                open = true
                start = item.at
                end = nil
                tools = 0
                last = nil
                lastIsReply = false
            case .item(let item):
                end = item.doneAt ?? item.at ?? end
                last = entry.id
                lastIsReply = item.kind == .assistant && item.state == .complete
            case .work(_, let ids, _):
                for id in ids {
                    guard let item = work[id] else { continue }
                    if item.kind == .tool { tools += 1 }
                    end = item.doneAt ?? item.at ?? end
                }
                last = entry.id
                lastIsReply = false
            }
        }
        if !running { close() }
        return footers
    }
}
