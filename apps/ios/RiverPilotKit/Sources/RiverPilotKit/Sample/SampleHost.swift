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
    /// What waits on the user besides the questions and approvals.
    private var needs: [NeedRow]
    /// Each thread's newest turn: a stop or a newer turn drops an older one's answer.
    private var turns: [String: Int] = [:]
    private var seq: Int
    /// The plans the user had built: the revision, and the message that asked for it.
    private var built: [String: (revision: Double, request: String)] = [:]
    /// The sample pull requests the user merged: they leave the dashboard.
    private var merged: Set<String> = []

    init(now: Date) {
        started = now
        threads = SampleContent.threads(now: now)
        transcripts = SampleContent.transcripts(now: now)
        needs = SampleContent.needs(now: now)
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
            return Reply(result: try JSONValue(encoding: dashboard()))
        case "pr_check_log": return try checkLog(args)
        case "merge_pr": return try merge(args)
        case "models":
            return Reply(result: try JSONValue(encoding: SampleContent.models))
        case "plans":
            // The list is a plan's summary: its steps as counts, as a River Pilot lists them.
            return Reply(result: ["plans": .array(plans().map(Self.summary)), "threads": []])
        case "plan":
            return Reply(result: try document(args["id"], in: plans()))
        case "build_plan": return try build(args)
        case "read_brief":
            let briefs = SampleContent.briefs(now: started)
            return Reply(result: args["id"] == nil ? ["briefs": .array(briefs)] : try document(args["id"], in: briefs))
        case "needs":
            // A pull request merged here no longer waits.
            let open = needs.filter { need in need.pullRequestURL.map(merged.contains) != true }
            return Reply(result: try JSONValue(encoding: NeedsReply(needs: open, total: open.count)))
        case "create_thread", "create_thread_with_options": return try create(args)
        case "list_dir": return Reply(result: try JSONValue(encoding: try folder(args["path"]?.stringValue)))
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
            } + SampleContent.retired(now: started),
            items: transcripts.values.joined().filter { $0.isPendingRequest || ($0.kind == .tool && $0.state == .running) }
                .sorted { ($0.seq ?? 0) < ($1.seq ?? 0) },
            outstandingRequests: [], warps: SampleContent.warps,
            capabilities: Capabilities(
                dashboard: true, questionBatches: true, questionDismiss: true, placementEdits: true,
                newThreads: true, models: true, modelSettings: true,
                documents: true, titleEdits: true, buildPlan: true, mergePr: true))
    }

    /// The sample's pull requests with each one's checks, less what was merged here.
    private func dashboard() -> MobileDashboard {
        var dashboard = SampleContent.dashboard(now: started)
        dashboard.prs.removeAll { merged.contains($0.url) }
        dashboard.totalPRs = dashboard.prs.count
        dashboard.settled = merged.sorted().map { SettledPR(url: $0, lastCheckedAt: SampleContent.timestamp(Date())) }
        for index in dashboard.prs.indices {
            let running = dashboard.prs[index].checks == "pending"
            dashboard.prs[index].checkDetails = [
                PullRequestCheck(name: "Build", state: "passed", link: "", required: true),
                PullRequestCheck(name: "Unit tests", state: running ? "pending" : "passed", link: "", required: true),
                PullRequestCheck(name: "Lint", state: "passed", link: "", required: false),
                PullRequestCheck(name: Self.failedCheck, state: running ? "failed" : "skipped", link: "", required: false),
            ]
        }
        return dashboard
    }

    private static let failedCheck = "Docs links"

    private func checkLog(_ args: JSONValue) throws -> Reply {
        let check = args["check"]?.stringValue ?? ""
        guard dashboard().prs.contains(where: { $0.url == args["url"]?.stringValue }) else {
            throw Refusal(message: "This pull request is gone.")
        }
        guard check == Self.failedCheck else { throw Refusal(message: "\(check) has no log to read.") }
        let log = """
            Run python tools/check_links.py docs/
            Checking 42 pages
            docs/index.md: 18 links ok
            docs/sweeps.md: 9 links ok
            docs/warmup.md: 6 links ok
            docs/warmup.md:31: broken link ./schedules.md#linear-warmup (no such anchor)
            docs/resume.md: 11 links ok
            docs/loader.md: 7 links ok
            warning: docs/loader.md:12 redirects to https://example.com/loader/read-ahead
            1 broken link in 42 pages
            Error: Process completed with exit code 1.
            """
        return Reply(result: ["check": .string(check), "head": "4f2a9c1", "log": .string(log)])
    }

    private mutating func merge(_ args: JSONValue) throws -> Reply {
        let method = args["method"]?.stringValue ?? "squash"
        guard MergeMethod(rawValue: method) != nil else { throw Refusal(message: "method must be squash, rebase, or merge, got \"\(method)\"") }
        guard let pr = dashboard().prs.first(where: { $0.url == args["url"]?.stringValue }) else {
            throw Refusal(message: "This pull request is gone.")
        }
        guard pr.checks != "pending" else { throw Refusal(message: "Required check “Unit tests” is still running.") }
        merged.insert(pr.url)
        return Reply(result: ["outcome": "merged", "summary": .string("Merged #\(pr.number ?? 0) into main.")])
    }

    /// The plans, each marked with the revision the user had built.
    private func plans() -> [JSONValue] {
        SampleContent.plans(now: started).map { plan in
            guard case .object(var fields) = plan, let id = fields["id"]?.stringValue, let build = built[id] else { return plan }
            fields["builtRevision"] = .number(build.revision)
            fields["buildRequest"] = .string(build.request)
            return .object(fields)
        }
    }

    private static func summary(_ plan: JSONValue) -> JSONValue {
        guard case .object(var fields) = plan else { return plan }
        fields.removeValue(forKey: "text")
        fields.removeValue(forKey: "todos")
        return .object(fields)
    }

    /// Builds a plan as a River Pilot does (`build_plan`): its thread starts work on the
    /// revision asked for, and a revision that is no longer the newest is refused.
    private mutating func build(_ args: JSONValue) throws -> Reply {
        guard let plan = plans().first(where: { $0["id"] == args["id"] }), let id = plan["id"]?.stringValue else {
            throw Refusal(message: "This plan is gone.")
        }
        guard let revision = args["revision"]?.numberValue else { throw Refusal(message: "Plan revision is required") }
        guard revision == plan["revision"]?.numberValue else { throw Refusal(message: "This plan changed. Open it again to build the newest revision.") }
        if let asked = args["threadId"]?.stringValue, !asked.isEmpty, asked != plan["threadId"]?.stringValue {
            throw Refusal(message: "Plan not found in this thread")
        }
        let thread = threads[try index(of: plan["threadId"])].id
        let request = UUID().uuidString.lowercased()
        built[id] = (revision, request)
        let title = plan["title"]?.stringValue ?? "the plan"
        let message = append(thread, id: request, kind: .user, text: "Build the plan “\(title)”.")
        let settled = settle(thread)
        return Reply(
            result: ["id": .string(id), "threadId": .string(thread), "builtRevision": .number(revision), "buildRequest": .string(request)],
            events: settled + [itemEvent(message)] + start(thread),
            later: owe(thread, "This is a sample plan, so nothing is built. On your own computer, your agent works through the steps and checks each one off here."))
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
        case "complete_need", "dismiss_need":
            let need = action["need"]?.stringValue
            guard needs.contains(where: { $0.id == need && $0.threadId == thread }) else { throw Refusal(message: "This request is gone.") }
            needs.removeAll { $0.id == need && $0.threadId == thread }
            return Reply()
        case "set_unread":
            threads[index].unread = action["unread"]?.boolValue == true
        case "set_title":
            let title = action["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { throw Refusal(message: "A thread needs a title.") }
            threads[index].title = title
        case "set_placement":
            guard let placement = action["placement"]?.stringValue.flatMap(Placement.init(rawValue:)) else {
                throw Refusal(message: "The sample computer does not know that place.")
            }
            threads[index].placement = placement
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
        // The options of `create_thread_with_options`; `create_thread` sends none.
        var cwd = args["cwd"]?.stringValue ?? "~/code/training"
        if args["createWorktree"]?.boolValue == true {
            cwd = "~/.river-pilot/worktrees/\(args["branch"]?.stringValue ?? "thread-\(id.prefix(8))")"
        }
        var thread = RiverPilotThread(
            id: id, title: title, cwd: cwd, model: args["model"]?.stringValue ?? SampleContent.models.defaultModel,
            effort: args["effort"]?.stringValue ?? SampleContent.models.defaultEffort,
            position: (threads.compactMap(\.position).max() ?? 0) + 1, lastUsedAt: SampleContent.timestamp(Date()), status: .running,
            warp: args["warp"]?.stringValue)
        thread.contextWindow = args["contextWindow"]?.numberValue.map { Int64($0) }
        threads.append(thread)
        var message = append(id, id: request, kind: .user, text: prompt)
        if let attachments = try args["attachments"]?.decode([Attachment].self), !attachments.isEmpty {
            message.attachments = attachments
            transcripts[id] = [message]
        }
        return Reply(
            result: ["id": .string(id)], events: [threadEvent(thread), itemEvent(message)] + start(id), later: owe(id, Self.sampleAnswer))
    }

    /// The sample computer's folders, as `list_dir` lists a real one's: the
    /// folders in `path`, or in the default workspace when none is given.
    private static let sampleFolders: [String: [(name: String, git: Bool)]] = [
        "/Users/sam": [("code", false), ("Documents", false), ("notes", true)],
        "/Users/sam/code": [("evals", true), ("infra", true), ("training", true), ("website", true)],
        "/Users/sam/code/training": [("configs", false), ("reports", false), ("scripts", false), ("src", false)],
        "/Users/sam/code/evals": [("harness", false), ("suites", false)],
        "/Users/sam/code/infra": [("charts", false), ("terraform", false)],
        "/Users/sam/code/website": [("content", false), ("src", false)],
        "/Users/sam/Documents": [("papers", false)],
    ]

    private func folder(_ path: String?) throws -> RemoteFolder {
        var path = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if path.isEmpty { path = "/Users/sam/code" }
        if path == "~" || path.hasPrefix("~/") { path = "/Users/sam" + path.dropFirst() }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path == "/Users/sam" || path.hasPrefix("/Users/sam/") else { throw Refusal(message: "Opening directory \(path)") }
        guard !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
            throw Refusal(message: "Refusing hidden or Git metadata directory: \(path)")
        }
        let entries = (Self.sampleFolders[path] ?? []).map {
            RemoteFolder.Entry(name: $0.name, path: "\(path)/\($0.name)", isGitRepo: $0.git)
        }
        return RemoteFolder(path: path, entries: entries)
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
