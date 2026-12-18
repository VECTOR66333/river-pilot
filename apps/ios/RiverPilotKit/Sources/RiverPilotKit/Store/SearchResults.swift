import Foundation

/// A history entry with the host whose dashboard listed it.
public struct HostedHistory: Identifiable, Hashable, Sendable {
    public let hostId: String
    public let entry: HistoryEntry

    public init(hostId: String, entry: HistoryEntry) {
        self.hostId = hostId
        self.entry = entry
    }

    public var id: String { "\(entry.threadHost ?? hostId)/\(entry.id)" }
    public var key: ThreadKey { ThreadKey(host: entry.threadHost ?? hostId, thread: entry.threadId) }

    /// Each host's history, each entry once and newest first: several Macs'
    /// dashboards can list the same event under the thread that owns it.
    public static func merged(_ entries: [HostedHistory]) -> [HostedHistory] {
        var seen = Set<String>()
        return entries.sorted { $0.hostId < $1.hostId }.filter { seen.insert($0.id).inserted }.sorted {
            if $0.entry.at != $1.entry.at { return $0.entry.at > $1.entry.at }
            return $0.id < $1.id
        }
    }
}

extension HistoryEntry {
    /// The entry's text from its first whole sentence. A result the host
    /// clipped can begin partway through a word; that fragment is dropped
    /// when a sentence starts soon after it.
    public var summary: String {
        let text = Self.prose(self.text)
        guard let first = text.first, first.isLowercase else { return text }
        var start: String.Index?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { _, range, _, stop in
            if range.lowerBound > text.startIndex {
                start = range.lowerBound
                stop = true
            }
        }
        guard let start, text.distance(from: text.startIndex, to: start) <= 160 else { return text }
        let rest = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? text : rest
    }

    /// Markdown's lines as one run of prose: each line's list, quote or
    /// heading marker dropped, the lines joined by spaces. Inline marks stay
    /// for the row to draw.
    static func prose(_ markdown: String) -> String {
        markdown.split(whereSeparator: \.isNewline).map { line -> Substring in
            var line = line.drop { $0 == " " || $0 == "\t" }
            for marker in ["- ", "* ", "+ ", "> "] where line.hasPrefix(marker) {
                line = line.dropFirst(marker.count)
            }
            if line.hasPrefix("#") { line = line.drop { $0 == "#" }.drop { $0 == " " } }
            let digits = line.prefix { $0.isNumber }
            if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") { line = line.dropFirst(digits.count + 2) }
            return line
        }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    }
}

/// A plan or a brief as its computer lists it.
public struct HostedDocument: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case plan, brief }

    public let hostId: String
    public let documentId: String
    public let kind: Kind
    public let title: String
    public let summary: String?
    public let threadTitle: String?
    /// How far a plan is, in words.
    public let progress: String?
    public let completed: Bool
    public let at: String?

    public init(
        hostId: String, documentId: String, kind: Kind, title: String, summary: String? = nil, threadTitle: String? = nil,
        progress: String? = nil, completed: Bool = false, at: String? = nil
    ) {
        (self.hostId, self.documentId, self.kind, self.title) = (hostId, documentId, kind, title)
        (self.summary, self.threadTitle, self.progress, self.completed, self.at) = (summary, threadTitle, progress, completed, at)
    }

    public var id: String { "\(hostId)/\(kind)/\(documentId)" }
}

/// One search over what the phone holds: threads, briefs, plans, pull requests
/// and recorded results. It matches the way the system's search does, ignoring
/// case, accents and width.
public struct SearchResults: Sendable {
    public var threads: [FleetThread] = []
    public var briefs: [HostedDocument] = []
    public var plans: [HostedDocument] = []
    public var pullRequests: [HostedPR] = []
    public var history: [HostedHistory] = []

    public var count: Int { threads.count + briefs.count + plans.count + pullRequests.count + history.count }
    public var isEmpty: Bool { count == 0 }

    public init() {}

    public init(
        _ query: String, threads: [FleetThread], documents: [HostedDocument] = [], pullRequests: [HostedPR], history: [HostedHistory],
        limit: Int = 25
    ) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        func matches(_ text: String?) -> Bool { Self.matches(text, query) }
        // A thread's own title counts for more than the warp or folder it shares with others.
        let titled = threads.filter { matches($0.thread.title) }
        let named = Set(titled.map(\.id))
        let placed = threads.filter { !named.contains($0.id) && (matches($0.warpName) || matches($0.folder)) }
        self.threads = Array((titled + placed).prefix(limit))
        let found = documents.filter { matches($0.title) || matches($0.summary) || matches($0.threadTitle) }
            .sorted { ($0.at ?? "", $1.id) > ($1.at ?? "", $0.id) }
        self.briefs = Array(found.filter { $0.kind == .brief }.prefix(limit))
        self.plans = Array(found.filter { $0.kind == .plan }.prefix(limit))
        // Every address holds "github" and "pull": only a pasted one, or an owner/name, is looked for there.
        let address = query.contains("/")
        self.pullRequests = Array(
            pullRequests.filter {
                matches($0.pr.title) || matches($0.pr.number.map { "#\($0)" }) || matches($0.pr.threadTitle) || (address && matches($0.pr.url))
            }.prefix(limit))
        self.history = Array(
            HostedHistory.merged(history).filter { matches($0.entry.text) || matches($0.entry.threadTitle) }.prefix(limit))
    }

    public static func matches(_ text: String?, _ query: String) -> Bool { text?.localizedStandardContains(query) == true }
}

extension FleetThread {
    /// The name of the folder it works in.
    public var folder: String? { thread.cwd.split(separator: "/").last.map(String.init) }
}
