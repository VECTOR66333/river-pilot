import Foundation

/// How a message joins a thread that is working.
public enum SendDelivery: String, Codable, Sendable, CaseIterable {
    /// It joins the running turn at its next model call, and starts one on an idle thread.
    case steer
    /// It waits for the running turn to end (`Delivery::QueueAfterTurn`).
    case afterTurn = "queue_after_turn"

    /// A host that does not know `queue_after_turn` says so in its refusal:
    /// its parser names the variant, and a hub names what its linked host cannot do.
    static func refusesAfterTurn(_ message: String) -> Bool {
        message.contains(SendDelivery.afterTurn.rawValue) || message.contains("cannot queue messages after the current turn")
    }

    static let afterTurnRefusal = "That computer’s River Pilot is too old to queue a message after the turn. Retry sends it now."
}

extension Action {
    /// A `send` as the host parses it, with how it joins a running turn. Any other action is as `json` says.
    public func json(delivery: SendDelivery) -> JSONValue {
        guard delivery != .steer, case .send = self, case .object(var fields) = json else { return json }
        fields["delivery"] = .string(delivery.rawValue)
        return .object(fields)
    }
}

/// What the phone may do with a message that waits for the turn to end
/// (`send_queued`, `edit_queued`, `delete_queued`).
public enum QueuedAction: Sendable, Equatable {
    /// Hands it to the running turn now.
    case sendNow(threadId: String, request: String)
    /// Replaces its text and files where given, and holds it back while `editing`.
    case edit(threadId: String, request: String, prompt: String? = nil, attachments: [Attachment]? = nil, editing: Bool)
    case delete(threadId: String, request: String)

    public var json: JSONValue {
        switch self {
        case .sendNow(let threadId, let request):
            return ["action": "send_queued", "id": .string(threadId), "request": .string(request), "delivery": "steer"]
        case .edit(let threadId, let request, let prompt, let attachments, let editing):
            var fields: [String: JSONValue] = [
                "action": "edit_queued", "id": .string(threadId), "request": .string(request), "editing": .bool(editing),
            ]
            if let prompt { fields["prompt"] = .string(prompt) }
            if let attachments { fields["attachments"] = (try? JSONValue(encoding: attachments)) ?? [] }
            return .object(fields)
        case .delete(let threadId, let request):
            return ["action": "delete_queued", "id": .string(threadId), "request": .string(request)]
        }
    }
}

/// What the phone is doing with a thread's queued messages, until the computer's list says the same.
public struct QueueControl: Equatable, Sendable {
    /// The queued message whose text is in the message box.
    public var editing: String?
    /// The edit is on its way to the computer.
    public var saving = false
    /// Messages asked to go now.
    public var sendingNow: Set<String> = []
    /// Messages asked to be deleted: they no longer show.
    public var deleting: Set<String> = []
    /// Why the last of these did not happen, said beside the messages.
    public var notice: String?

    public init() {}

    var isIdle: Bool { editing == nil && !saving && sendingNow.isEmpty && deleting.isEmpty && notice == nil }
}

extension ThreadStore {
    public func queueControl(_ key: ThreadKey) -> QueueControl { queueControls[key] ?? QueueControl() }

    /// Whether Send may offer to wait for the turn: not for a computer that refused it.
    public func canQueueAfterTurn(_ key: ThreadKey) -> Bool { !afterTurnRefused.contains(key.host) }

    private func control(_ key: ThreadKey, _ edit: (inout QueueControl) -> Void) {
        var control = queueControls[key] ?? QueueControl()
        // What the computer no longer lists needs no mark.
        let listed = Set((host(key.host)?.snapshot?.queued ?? []).filter { $0.threadId == key.thread }.map(\.id))
        control.sendingNow.formIntersection(listed)
        control.deleting.formIntersection(listed)
        edit(&control)
        let next = control.isIdle ? nil : control
        if queueControls[key] != next { queueControls[key] = next }
    }

    private func queueAct(_ key: ThreadKey, _ action: QueuedAction) async throws {
        _ = try await call(host: key.host, "act", args: ["action": action.json])
    }

    /// Runs `work` for the queued message `id` once everything asked of it
    /// before has been answered or has failed. A computer runs each call of
    /// a phone on its own, so two sent together can land in either order: a
    /// hold that lands after the save or the release that ends it would
    /// keep the message held with no editor open.
    private func inTurn(_ key: ThreadKey, id: String, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let chain = "\(key.host)/\(key.thread)/\(id)"
        let turn = UUID()
        let earlier = queueChains[chain]?.task
        let task = Task { @MainActor in
            await earlier?.value
            await work()
            if queueChains[chain]?.id == turn { queueChains[chain] = nil }
        }
        queueChains[chain] = (turn, task)
        return task
    }

    private static func said(_ error: any Error) -> String {
        if case RelayError.hostError(_, _, let message) = error { return message }
        return "Reconnect and try again."
    }

    public func dismissQueueNotice(_ key: ThreadKey) {
        control(key) { $0.notice = nil }
    }

    /// Hands a queued message to the running turn.
    @discardableResult
    public func sendQueuedNow(_ key: ThreadKey, id: String) -> Task<Void, Never> {
        guard !queueControl(key).sendingNow.contains(id) else { return Task {} }
        control(key) { $0.sendingNow.insert(id); $0.notice = nil }
        return inTurn(key, id: id) { [self] in
            do {
                try await queueAct(key, .sendNow(threadId: key.thread, request: id))
            } catch {
                control(key) { $0.sendingNow.remove(id); $0.notice = "Not sent now. \(Self.said(error))" }
            }
        }
    }

    /// Deletes a queued message. It leaves the list at once, and returns if the computer did not delete it.
    @discardableResult
    public func deleteQueued(_ key: ThreadKey, id: String) -> Task<Void, Never> {
        guard !queueControl(key).deleting.contains(id) else { return Task {} }
        control(key) { $0.deleting.insert(id); $0.notice = nil }
        return inTurn(key, id: id) { [self] in
            do {
                try await queueAct(key, .delete(threadId: key.thread, request: id))
            } catch {
                control(key) { $0.deleting.remove(id); $0.notice = "Not deleted. \(Self.said(error))" }
            }
        }
    }

    /// Puts a queued message's text and files in the message box, and asks
    /// the computer to hold the message back until the edit ends. Only into
    /// an empty box: a draft is never written over.
    @discardableResult
    public func beginQueuedEdit(_ key: ThreadKey, message: QueuedMessage) -> Task<Void, Never> {
        let session = editComposer(key)
        guard queueControl(key).editing == nil, session.draft.isEmpty, !session.isUploading else { return Task {} }
        let attachments = message.attachments ?? []
        session.draft.restore(message.prompt, attachments: attachments)
        let opened = session.draft
        control(key) { $0.editing = message.id; $0.notice = nil }
        return inTurn(key, id: message.id) { [self] in
            do {
                try await queueAct(key, .edit(threadId: key.thread, request: message.id, editing: true))
            } catch {
                // A save asked for meanwhile goes next, and says itself whether the computer took it.
                guard queueControl(key).editing == message.id, !queueControl(key).saving else { return }
                // Only the text this put there is taken back; words typed since stay.
                if session.draft == opened { session.draft.clear() }
                control(key) { $0.editing = nil; $0.notice = "Not opened for editing. \(Self.said(error))" }
            }
        }
    }

    /// Saves the message box over the queued message being edited, and lets
    /// it wait for the turn again. The text returns to the box if the
    /// computer did not take it. `nil` when there is nothing to save.
    @discardableResult
    public func saveQueuedEdit(_ key: ThreadKey) -> Task<Void, Never>? {
        let session = editComposer(key)
        let current = queueControl(key)
        guard let id = current.editing, !current.saving, !session.isUploading,
            let submission = session.draft.takeSubmission()
        else { return nil }
        control(key) { $0.saving = true; $0.notice = nil }
        return inTurn(key, id: id) { [self] in
            do {
                try await queueAct(
                    key,
                    .edit(
                        threadId: key.thread, request: id, prompt: submission.prompt, attachments: submission.attachments,
                        editing: false))
                control(key) { if $0.editing == id { $0.editing = nil }; $0.saving = false }
            } catch {
                // What was typed since goes under the edit that returns.
                let later = session.draft
                session.draft.restore(
                    later.trimmedText.isEmpty ? submission.prompt : "\(submission.prompt)\n\n\(later.text)",
                    attachments: submission.attachments + later.attachments.filter { !submission.attachments.contains($0) })
                if case RelayError.hostError(_, _, let message) = error {
                    // The message went, or is going: the text can still be sent as a new one.
                    control(key) { $0.editing = nil; $0.saving = false; $0.notice = "Not saved. \(message)" }
                } else {
                    control(key) { $0.saving = false; $0.notice = "Not saved. Reconnect and send again." }
                }
            }
        }
    }

    /// Ends an edit without saving: the box empties and the message waits for the turn as it was.
    @discardableResult
    public func cancelQueuedEdit(_ key: ThreadKey) -> Task<Void, Never> {
        guard let id = queueControl(key).editing, !queueControl(key).saving else { return Task {} }
        editComposer(key).draft.clear()
        control(key) { $0.editing = nil; $0.notice = nil }
        return releaseQueuedEdit(key, id: id)
    }

    /// Lets a message held for editing wait for the turn again, as it is.
    @discardableResult
    public func releaseQueuedEdit(_ key: ThreadKey, id: String) -> Task<Void, Never> {
        inTurn(key, id: id) { [self] in
            do {
                try await queueAct(key, .edit(threadId: key.thread, request: id, editing: false))
            } catch {
                control(key) { $0.notice = "Still held for editing. \(Self.said(error))" }
            }
        }
    }
}

/// A passage quoted into a message.
public enum QuoteFormat {
    /// The most of a passage a quote carries.
    public static let limit = 1200

    /// The passage as a Markdown quote, under who said it, ending in the blank line a reply starts after.
    public static func quote(_ text: String, from source: String? = nil) -> String {
        var passage = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if passage.count > limit { passage = passage.prefix(limit).trimmingCharacters(in: .whitespacesAndNewlines) + "…" }
        guard !passage.isEmpty else { return "" }
        let lines = passage.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
        let header = source.flatMap { $0.isEmpty ? nil : "_From \($0):_\n" } ?? ""
        return "\(header)\(lines)\n\n"
    }

    /// The draft with the quote after what it already holds.
    public static func inserting(_ quote: String, into draft: String) -> String {
        guard !quote.isEmpty else { return draft }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return quote }
        return draft + (draft.hasSuffix("\n\n") ? "" : draft.hasSuffix("\n") ? "\n" : "\n\n") + quote
    }
}

/// A passage to quote in a thread's message box: what a brief, a plan or a
/// message hands over so the reply starts from it.
public struct QuoteRequest: Hashable, Sendable {
    public var key: ThreadKey
    public var text: String
    /// Who or what said it, as the quote's first line names it.
    public var source: String?

    public init(key: ThreadKey, text: String, source: String? = nil) {
        self.key = key
        self.text = text
        self.source = source
    }

    /// Adds the quote to the thread's draft, which shows it whenever the thread opens.
    @MainActor
    public func prefill(_ store: ThreadStore) {
        let session = store.editComposer(key)
        session.draft.text = QuoteFormat.inserting(QuoteFormat.quote(text, from: source), into: session.draft.text)
    }
}

/// The user's turns in a conversation, for the scrubber on its edge: built
/// off the main thread when messages arrive, and read by a touch.
public struct TurnIndex: Equatable, Sendable {
    public struct Stop: Equatable, Sendable, Identifiable {
        /// The transcript entry to scroll to.
        public let id: String
        /// The start of what the user wrote.
        public let preview: String
    }

    public static let previewLength = 90
    public static let empty = TurnIndex(stops: [])

    public let stops: [Stop]

    public init(stops: [Stop]) { self.stops = stops }

    public static func build(_ entries: [TranscriptEntry]) -> TurnIndex {
        var stops: [Stop] = []
        for case .item(let item) in entries where item.kind == .user && item.from == nil {
            stops.append(Stop(id: item.id, preview: preview(item)))
        }
        return TurnIndex(stops: stops)
    }

    private static func preview(_ item: Item) -> String {
        let source = item.answers?.first?.answer ?? item.text
        let line = source.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        if line.isEmpty { return (item.attachments ?? []).isEmpty ? "Message" : "Attachment" }
        return line.count > previewLength ? line.prefix(previewLength).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// The turn under a touch `fraction` of the way down the track, the oldest at the top.
    public func index(at fraction: Double) -> Int? {
        guard !stops.isEmpty else { return nil }
        guard fraction.isFinite else { return 0 }
        return min(stops.count - 1, max(0, Int(fraction * Double(stops.count))))
    }

    /// Where the ticks go down the track, each a fraction of it: one a turn, thinned to `limit` where there are more.
    public func ticks(limit: Int) -> [Double] {
        let count = stops.count
        guard count > 0, limit > 0 else { return [] }
        let shown = min(count, limit)
        return (0..<shown).map { (Double($0) + 0.5) / Double(shown) }
    }

    /// The tick that stands for turn `index` among `ticks(limit:)`.
    public func tick(for index: Int, limit: Int) -> Int {
        let shown = min(stops.count, limit)
        guard shown > 0 else { return 0 }
        return min(shown - 1, max(0, index * shown / max(1, stops.count)))
    }
}
