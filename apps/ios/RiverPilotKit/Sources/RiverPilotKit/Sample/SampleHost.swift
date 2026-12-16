import Foundation

/// The sample computer's threads and transcripts, changed by what the user
/// does. It answers calls as a River Pilot does (`crates/core`), from memory.
struct SampleHost {
    /// What a call it does not serve is refused with.
    struct Refusal: Error, Equatable { let message: String }

    struct Reply {
        var result: JSONValue = [:]
        /// What changed, sent ahead of the result as a River Pilot does.
        var events: [RuntimeEvent] = []
        /// The sample agent's answer, a moment later.
        var later: Later?
    }

    /// An answer the sample agent owes `thread` for its turn `turn`.
    struct Later: Equatable {
        let thread: String
        let turn: Int
        let text: String
    }

    private let started: Date
    private var threads: [RiverPilotThread]
    private var transcripts: [String: [Item]]
    /// Each thread's newest turn: a stop or a newer turn drops an older one's answer.
    private var turns: [String: Int] = [:]
    private var seq: Int

    init(now: Date) {
        started = now
        threads = SampleContent.threads(now: now)
        transcripts = SampleContent.transcripts(now: now)
        seq = transcripts.values.joined().compactMap(\.seq).max() ?? 0
    }

    mutating func answer(_ call: String, _ args: JSONValue) throws -> Reply {
        switch call {
        case "snapshot":
            return Reply(result: try JSONValue(encoding: snapshot()))
        case "transcript_page":
            let thread = args["threadId"]?.stringValue ?? ""
            return Reply(result: try JSONValue(encoding: TranscriptPage(threadId: thread, items: transcripts[thread] ?? [], related: nil, before: nil)))
        case "dashboard":
            return Reply(result: try JSONValue(encoding: SampleContent.dashboard(now: started)))
        case "models":
            return Reply(result: try JSONValue(encoding: SampleContent.models))
        case "plans":
            return Reply(result: ["plans": .array(SampleContent.plans(now: started)), "threads": []])
        case "plan":
            return Reply(result: try document(args["id"], in: SampleContent.plans(now: started)))
        case "read_brief":
            let briefs = SampleContent.briefs(now: started)
            return Reply(result: args["id"] == nil ? ["briefs": .array(briefs)] : try document(args["id"], in: briefs))
        case "create_thread": return try create(args)
        case "answer_question", "dismiss_question": return try settleQuestion(args, answered: call == "answer_question")
        case "act", "command": return try act(args["action"] ?? [:])
        case "unpair": return Reply()
        default: throw Refusal(message: "The sample computer does not do this.")
        }
    }

    /// The sample agent's answer, unless a stop or a newer turn came first:
    /// it joins the transcript only now.
    mutating func finish(_ later: Later) -> [RuntimeEvent] {
        guard turns[later.thread] == later.turn else { return [] }
        let reply = append(later.thread, id: UUID().uuidString.lowercased(), kind: .assistant, text: later.text)
        return [itemEvent(reply)] + end(later.thread)
    }

    // MARK: - Calls

    private func snapshot() -> Snapshot {
        Snapshot(
            threads: threads.map { thread in
                var shown = thread
                shown.runningTools = (transcripts[thread.id] ?? []).filter { $0.kind == .tool && $0.state == .running }.map(\.id)
                return shown
            },
            items: transcripts.values.joined().filter { $0.isPendingRequest || ($0.kind == .tool && $0.state == .running) }
                .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) },
            outstandingRequests: [], warps: SampleContent.warps,
            capabilities: Capabilities(
                dashboard: true, questionBatches: true, questionDismiss: true, newThreads: true, models: true, modelSettings: true,
                documents: true))
    }

    private func document(_ id: JSONValue?, in documents: [JSONValue]) throws -> JSONValue {
        guard let found = documents.first(where: { $0["id"] == id }) else { throw Refusal(message: "This document is gone.") }
        return found
    }

    private mutating func act(_ action: JSONValue) throws -> Reply {
        switch action["action"]?.stringValue {
        case "stop_all": return stopAll()
        case "resume_all": return Reply(result: try JSONValue(encoding: ResumedAll()))
        default: break
        }
        let index = try index(of: action["id"])
        let thread = threads[index].id
        switch action["action"]?.stringValue {
        case "send":
            let request = action["request"]?.stringValue ?? UUID().uuidString.lowercased()
            // A retry of a send it already has changes nothing.
            guard transcripts[thread]?.contains(where: { $0.id == request }) != true else { return Reply(result: ["repeated": true]) }
            let message = append(thread, id: request, kind: .user, text: action["prompt"]?.stringValue ?? "")
            // A message in place of an answer settles what the thread waited on, and what it ran.
            let settled = settle(thread)
            return Reply(events: settled + [itemEvent(message)] + start(thread), later: owe(thread, Self.sampleAnswer))
        case "stop", "kill_thread", "cancel_tool":
            return Reply(events: stop(thread))
        case "approve":
            let allow = action["allow"]?.boolValue == true
            let resolved = change(thread) { $0.kind == .approval && $0.state == .pending } to: { $0.state = .resolved }
            return Reply(
                events: resolved.map(itemEvent) + start(thread),
                later: owe(thread, allow ? "Published. The team has the link to the step 48,000 report." : "Left unpublished. The report stays in `reports/`."))
        case "set_unread":
            threads[index].unread = action["unread"]?.boolValue == true
        case "set_model":
            threads[index].model = action["model"]?.stringValue ?? threads[index].model
            threads[index].effort = action["effort"]?.stringValue
            threads[index].contextWindow = action["contextWindow"]?.numberValue.map { Int64($0) }
            return Reply(result: try JSONValue(encoding: threads[index]), events: [threadEvent(threads[index])])
        default:
            throw Refusal(message: "The sample computer does not do this.")
        }
        return Reply(events: [threadEvent(threads[index])])
    }

    private mutating func create(_ args: JSONValue) throws -> Reply {
        guard let id = args["id"]?.stringValue, let request = args["request"]?.stringValue, let prompt = args["prompt"]?.stringValue else {
            throw Refusal(message: "A new thread needs a message.")
        }
        guard !threads.contains(where: { $0.id == id }) else { return Reply(result: ["id": .string(id)]) }
        let title = prompt.split(separator: "\n").first.map { String($0.prefix(60)) } ?? "New thread"
        let thread = RiverPilotThread(
            id: id, title: title, cwd: "~/code/training", model: SampleContent.models.defaultModel, effort: SampleContent.models.defaultEffort,
            position: (threads.compactMap(\.position).max() ?? 0) + 1, lastUsedAt: SampleContent.timestamp(Date()), status: .running,
            warp: args["warp"]?.stringValue)
        threads.append(thread)
        let message = append(id, id: request, kind: .user, text: prompt)
        return Reply(
            result: ["id": .string(id)], events: [threadEvent(thread), itemEvent(message)] + start(id), later: owe(id, Self.sampleAnswer))
    }

    private mutating func settleQuestion(_ args: JSONValue, answered: Bool) throws -> Reply {
        let thread = threads[try index(of: args["threadId"])].id
        let answers = try args["answers"]?.decode([String: Answer].self) ?? [:]
        let resolved = change(thread) { $0.kind == .question && $0.state == .pending } to: { item in
            item.state = .resolved
            if !answered { item.request?.dismissed = true }
            let questions = item.request?.questions?.map { question in
                var filled = question
                filled.answer = answers[question.id]
                return filled
            }
            item.request?.questions = questions
        }
        guard answered else { return Reply(events: resolved.map(itemEvent) + stop(thread)) }
        let answer = answers.values.first
        let choice = answer?.selected.first ?? answer.map(\.text)
        return Reply(
            events: resolved.map(itemEvent) + start(thread),
            later: owe(thread, "Restarting with your answer\(choice.map { ", “\($0)”" } ?? ""). I’ll watch the first 1,000 steps and tell you if the loss moves."))
    }

    private mutating func stopAll() -> Reply {
        let busy = threads.filter(\.hasActiveTurn).map(\.id)
        let events = busy.flatMap { stop($0) }
        return Reply(result: (try? JSONValue(encoding: StoppedAll(stopped: busy.count))) ?? [:], events: events)
    }

    // MARK: - Turns

    private static let sampleAnswer =
        "This is a sample thread, so nothing runs. On your own computer, your agent picks this up and answers here."

    private func index(of id: JSONValue?) throws -> Int {
        guard let index = threads.firstIndex(where: { $0.id == id?.stringValue }) else { throw Refusal(message: "This thread is gone.") }
        return index
    }

    private mutating func start(_ thread: String) -> [RuntimeEvent] { [set(thread, .running)] }

    private mutating func end(_ thread: String) -> [RuntimeEvent] { [set(thread, .idle)] }

    private mutating func stop(_ thread: String) -> [RuntimeEvent] {
        turns[thread, default: 0] += 1
        return settle(thread) + end(thread)
    }

    private mutating func owe(_ thread: String, _ text: String) -> Later {
        turns[thread, default: 0] += 1
        return Later(thread: thread, turn: turns[thread] ?? 0, text: text)
    }

    private mutating func set(_ thread: String, _ status: ThreadStatus) -> RuntimeEvent {
        if let index = threads.firstIndex(where: { $0.id == thread }) {
            threads[index].status = status
            threads[index].lastUsedAt = SampleContent.timestamp(Date())
        }
        return RuntimeEvent(kind: "status", threadId: thread, status: status, turn: status == .running)
    }

    /// Ends everything `thread` waits on or runs.
    private mutating func settle(_ thread: String) -> [RuntimeEvent] {
        change(thread) { $0.isPendingRequest || ($0.kind == .tool && $0.state == .running) } to: { item in
            if item.kind == .question { item.request?.dismissed = true }
            item.state = item.kind == .tool ? .complete : .resolved
            item.doneAt = SampleContent.timestamp(Date())
        }.map(itemEvent)
    }

    private mutating func append(_ thread: String, id: String, kind: ItemKind, text: String) -> Item {
        seq += 1
        let at = SampleContent.timestamp(Date())
        let item = Item(
            id: id, seq: seq, threadId: thread, kind: kind, text: text, state: .complete, at: at, doneAt: at,
            notification: kind == .assistant ? true : nil, display: "reply")
        transcripts[thread, default: []].append(item)
        return item
    }

    /// Edits the thread's items that match, and returns them as they are now.
    private mutating func change(_ thread: String, where matches: (Item) -> Bool, to edit: (inout Item) -> Void) -> [Item] {
        var items = transcripts[thread] ?? []
        var changed: [Item] = []
        for index in items.indices where matches(items[index]) {
            edit(&items[index])
            changed.append(items[index])
        }
        transcripts[thread] = items
        return changed
    }

    private func itemEvent(_ item: Item) -> RuntimeEvent { RuntimeEvent(kind: "item", threadId: item.threadId, item: item) }

    private func threadEvent(_ thread: RiverPilotThread) -> RuntimeEvent { RuntimeEvent(kind: "thread", threadId: thread.id, thread: thread) }
}
