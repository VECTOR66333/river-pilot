import Foundation

/// The pending requests docked above a thread's composer, which one is shown,
/// and whether the panel is collapsed into its one-line pill.
public struct DockedSelection: Equatable, Sendable {
    /// All pending questions and approvals in this thread, oldest first.
    public let requests: [Item]
    /// Index of the currently focused request inside `requests`.
    public let index: Int
    /// Whether the docked panel is collapsed into a one-line pill.
    public let isCollapsed: Bool

    public init(requests: [Item], index: Int, isCollapsed: Bool) {
        precondition(!requests.isEmpty, "DockedSelection requires at least one pending request")
        self.requests = requests
        self.index = min(max(index, 0), requests.count - 1)
        self.isCollapsed = isCollapsed
    }

    public var current: Item { requests[index] }
    public var count: Int { requests.count }
    public var hasPrevious: Bool { index > 0 }
    public var hasNext: Bool { index + 1 < requests.count }

    /// The request the thread composer answers, or `nil` while collapsed so the
    /// composer returns to a normal message box.
    public var composerTarget: Item? { isCollapsed ? nil : current }
}

/// Ordering, selection, stepping, and compact summaries for pending requests
/// docked above a thread's composer.
public enum DockedRequests {
    /// Every pending question or approval waiting in `threadID`, oldest first.
    /// The snapshot lists every request that waits; the shown entries add any
    /// pending item the snapshot does not carry yet.
    public static func pending(
        threadID: String,
        snapshot: Snapshot,
        shown: ArraySlice<TranscriptEntry>
    ) -> [Item] {
        let waiting = snapshot.items.filter { $0.threadId == threadID && $0.isPendingRequest }
        var seen = Set(waiting.map(\.id))
        var loaded: [Item] = []
        for entry in shown {
            guard case .item(let item) = entry, item.threadId == threadID, item.isPendingRequest else { continue }
            if seen.insert(item.id).inserted { loaded.append(item) }
        }
        return (waiting + loaded).sorted { lhs, rhs in
            let leftAt = lhs.at ?? ""
            let rightAt = rhs.at ?? ""
            if leftAt != rightAt { return leftAt < rightAt }
            let leftSeq = lhs.seq ?? Int.max
            let rightSeq = rhs.seq ?? Int.max
            if leftSeq != rightSeq { return leftSeq < rightSeq }
            return lhs.id < rhs.id
        }
    }

    /// Resolves which request to show given the user's selected request ID and
    /// collapse preference. Falls back to the oldest request when `selectedID`
    /// is nil or no longer pending.
    public static func resolve(
        pending: [Item],
        selectedID: String?,
        isCollapsed: Bool
    ) -> DockedSelection? {
        guard !pending.isEmpty else { return nil }
        let index = selectedID.flatMap { id in pending.firstIndex { $0.id == id } } ?? 0
        return DockedSelection(requests: pending, index: index, isCollapsed: isCollapsed)
    }

    /// Returns the request ID reached by stepping `delta` (`-1` or `+1`),
    /// clamped to `selection.requests`.
    public static func steppedID(from selection: DockedSelection, delta: Int) -> String {
        let next = min(max(selection.index + delta, 0), selection.requests.count - 1)
        return selection.requests[next].id
    }

    /// A one-line plain-text summary for the collapsed pill and keyboard bar.
    public static func previewText(for item: Item) -> String {
        if item.kind == .approval {
            let command = firstNonEmptyLine(of: item.text)
            return command.isEmpty ? "Needs your approval" : "Approve: \(command)"
        }
        let raw = item.request?.questions?.first?.question ?? item.text
        let line = firstNonEmptyLine(of: raw)
        guard !line.isEmpty else { return "Waiting on you" }
        return plainInline(line)
    }

    private static func firstNonEmptyLine(of text: String) -> String {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let collapsed = rawLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !collapsed.isEmpty { return collapsed }
        }
        return ""
    }

    private static func plainInline(_ line: String) -> String {
        guard let attributed = try? AttributedString(
            markdown: line,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return line }
        let stripped = String(attributed.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? line : stripped
    }
}

public extension Item {
    /// The lone question of a single-question request; `nil` for approvals and
    /// multi-question batches.
    var singleQuestion: Question? {
        guard kind == .question, let questions = request?.questions, questions.count == 1 else { return nil }
        return questions.first
    }
}

/// Per-request submission state for both `QuestionCard` and `ApprovalCard`,
/// built on `ActionSubmission` and stored per request ID on `ComposerSession`
/// so collapsing, focusing the composer, stepping between requests, or leaving
/// the thread never drops in-flight protection or failure feedback.
public struct RequestSubmission: Equatable, Sendable {
    public private(set) var action = ActionSubmission()
    /// For approvals: `true` for Allow, `false` for Deny.
    public private(set) var allow: Bool?
    /// Trimmed written answer text submitted with a single-question answer, so
    /// resolution pruning discards only what was actually sent and preserves
    /// newer unsent edits.
    public private(set) var submittedText: String?

    public init() {}

    public var phase: ActionFeedback { action.feedback }
    public var isSending: Bool { phase == .pending || phase == .unknown }
    public var isQuestionFailed: Bool { phase == .unsent || phase == .unconfirmed || phase == .refused }

    public mutating func begin(allow: Bool? = nil, submittedText: String? = nil) -> UUID? {
        guard let token = action.begin() else { return nil }
        self.allow = allow
        self.submittedText = submittedText
        return token
    }

    @discardableResult
    public mutating func failApproval(_ id: UUID, error: any Error) -> Bool {
        action.fail(id, error: error)
    }

    public mutating func failQuestion(_ id: UUID) {
        action.failUnsent(id)
        submittedText = nil
    }

    public mutating func reconcile(effectConfirmed: Bool) {
        action.reconcile(effectConfirmed: effectConfirmed)
        if effectConfirmed {
            allow = nil
            submittedText = nil
        }
    }
}
