import Foundation

/// What the sample computer holds: invented agents working on an invented
/// training run. It names no real person, company, model or repository.
enum SampleContent {
    static let spike = "5a000000-0000-4000-8000-000000000001"
    static let restart = "5a000000-0000-4000-8000-000000000002"
    static let warmup = "5a000000-0000-4000-8000-000000000003"
    static let report = "5a000000-0000-4000-8000-000000000004"
    static let loader = "5a000000-0000-4000-8000-000000000005"
    static let notes = "5a000000-0000-4000-8000-000000000006"

    static let restartQuestion = "restart-question"
    static let reportApproval = "report-approval"
    static let warmupTool = "warmup-3"

    private static let run = "5a000000-0000-4000-8000-0000000000b1"
    private static let evals = "5a000000-0000-4000-8000-0000000000b2"

    static let warps = [Warp(id: run, name: "Training run", color: 4), Warp(id: evals, name: "Evals", color: 2)]

    static let models = ModelList(
        models: [
            ModelOption(id: "sample-large", owner: "sample", efforts: ["low", "medium", "high"], contextWindows: [200_000]),
            ModelOption(id: "sample-fast", owner: "sample", efforts: ["low", "medium"], contextWindows: [200_000]),
        ], defaultModel: "sample-large", defaultEffort: "medium")

    static func threads(now: Date) -> [RiverPilotThread] {
        func thread(_ id: String, _ title: String, _ status: ThreadStatus, unread: Bool = false, warp: String?, minutesAgo: Int) -> RiverPilotThread {
            RiverPilotThread(
                id: id, title: title, cwd: "~/code/training", model: models.defaultModel, effort: models.defaultEffort,
                lastUsedAt: timestamp(now, minutesAgo: minutesAgo), status: status, unread: unread, warp: warp)
        }
        var threads = [
            thread(restart, "Restart from the last good checkpoint", .waiting, unread: true, warp: run, minutesAgo: 4),
            thread(spike, "Find what caused the loss spike", .idle, unread: true, warp: run, minutesAgo: 12),
            thread(warmup, "Compare warmup schedules", .running, warp: run, minutesAgo: 1),
            thread(report, "Publish the eval report", .waiting, unread: true, warp: evals, minutesAgo: 7),
            thread(loader, "Speed up the data loader", .idle, warp: evals, minutesAgo: 38),
            thread(notes, "Weekly run notes", .idle, warp: nil, minutesAgo: 175),
        ]
        for index in threads.indices { threads[index].position = index }
        return threads
    }

    /// Every thread's transcript, oldest first, dated back from `now`.
    static func transcripts(now: Date) -> [String: [Item]] {
        var seq = 0
        func item(
            _ thread: String, _ id: String, _ kind: ItemKind, _ text: String = "", minutesAgo: Int, state: ItemState = .complete,
            request: ItemRequest? = nil, tool: ToolCall? = nil
        ) -> Item {
            seq += 1
            let at = timestamp(now, minutesAgo: minutesAgo)
            return Item(
                id: id, seq: seq, threadId: thread, kind: kind, text: text, state: state, request: request, tool: tool, at: at,
                doneAt: state == .complete ? at : nil, notification: kind == .assistant ? true : nil, display: "reply")
        }
        func shell(_ command: String, output: String? = nil) -> ToolCall {
            ToolCall(name: "bash", arguments: ["command": .string(command)], output: output)
        }
        let question = "Which checkpoint should the run restart from?"
        return [
            spike: [
                item(spike, "spike-1", .user, "Loss jumped around step 48,200 last night. Find out why.", minutesAgo: 31),
                item(spike, "spike-2", .reasoning, "Check the loss curve first, then the data each worker read at that step.", minutesAgo: 30),
                item(spike, "spike-3", .tool, minutesAgo: 28, tool: shell("python tools/loss.py --from 48000 --to 48400", output: "step 48190  2.31\nstep 48200  4.87\nstep 48210  4.52")),
                item(spike, "spike-4", .tool, minutesAgo: 19, tool: shell("python tools/shards.py --step 48200", output: "shard 0412 read 9 times")),
                item(
                    spike, "spike-5", .assistant,
                    """
                    One data shard caused it. Shard `0412` was read **nine times** in a row, so the model saw the same pages over and over.

                    - Loss goes from 2.31 to 4.87 at step 48,200
                    - Every other shard was read once
                    - The resume code skips the shard counter after a restart

                    ```python
                    # resume.py
                    loader.seek(state.step)
                    loader.shard = state.shard  # was missing
                    ```

                    The fix is ready as a pull request, with a test that restarts mid-shard.
                    """, minutesAgo: 12),
            ],
            restart: [
                item(restart, "restart-1", .user, "Did we lose anything?", minutesAgo: 12),
                item(restart, "restart-2", .assistant, "Only the steps after the spike. Every checkpoint before it is safe.", minutesAgo: 11),
                item(restart, "restart-3", .user, "Once the loader fix is in, restart the run.", minutesAgo: 9),
                item(
                    restart, "restart-4", .assistant,
                    """
                    The fix is in. Two checkpoints are from before the spike:

                    | Checkpoint | Loss | To redo |
                    | --- | --- | --- |
                    | Step 48,000 | 2.31 | 40 min |
                    | Step 46,000 | 2.34 | 7 hours |

                    I would take 48,000. The choice is yours.
                    """, minutesAgo: 5),
                item(
                    restart, restartQuestion, .question, question, minutesAgo: 4, state: .pending,
                    request: ItemRequest(
                        id: restartQuestion, question: true,
                        questions: [
                            Question(id: restartQuestion, question: question, options: ["Step 48,000", "Step 46,000, to be safe"], multiple: false)
                        ])),
            ],
            warmup: [
                item(warmup, "warmup-1", .user, "Try three warmup lengths on the small model and tell me which is steadiest.", minutesAgo: 22),
                item(warmup, "warmup-2", .assistant, "500 and 1,000 steps are done. 2,000 is running now.", minutesAgo: 6),
                item(warmup, warmupTool, .tool, minutesAgo: 1, state: .running, tool: shell("python sweep.py --warmup 2000")),
            ],
            report: [
                item(report, "report-1", .user, "How does it look?", minutesAgo: 29),
                item(report, "report-2", .assistant, "Better. Coding moved the most, and nothing got worse.", minutesAgo: 28),
                item(report, "report-3", .user, "Write up the evals for step 48,000 and share the report with the team.", minutesAgo: 26),
                item(
                    report, "report-4", .assistant,
                    """
                    The report is written:

                    | Evals | Score | Change |
                    | --- | --- | --- |
                    | Coding | 71.4 | +3.1 |
                    | Reasoning | 64.0 | 0.0 |
                    | Writing | 78.2 | +0.8 |

                    Publishing it needs your OK.
                    """, minutesAgo: 8),
                item(
                    report, reportApproval, .approval, "python tools/publish.py reports/step-48000.html", minutesAgo: 7, state: .pending,
                    request: ItemRequest(id: reportApproval, question: false)),
            ],
            loader: [
                item(loader, "loader-1", .user, "Workers wait on data about 8% of the time. Can we get that down?", minutesAgo: 74),
                item(loader, "loader-2", .tool, minutesAgo: 52, tool: shell("python bench/loader.py", output: "wait 1.2% (was 8.1%)")),
                item(loader, "loader-3", .assistant, "Workers now read two batches ahead. Waiting fell from 8.1% to **1.2%** of each step.", minutesAgo: 38),
            ],
            notes: [
                item(notes, "notes-1", .user, "Draft this week's run notes.", minutesAgo: 181),
                item(notes, "notes-2", .assistant, "**This week**\n\n- The run passed step 48,000\n- Coding evals are up 3.1 points\n- One loss spike, traced to a repeated shard", minutesAgo: 175),
            ],
        ]
    }

    static func dashboard(now: Date) -> MobileDashboard {
        let titles = Dictionary(uniqueKeysWithValues: threads(now: now).map { ($0.id, $0.title) })
        func pull(_ number: Int, _ thread: String, _ title: String, checks: String, review: String) -> DashboardPR {
            // example.com is reserved for examples: a tap reaches a page that says so.
            let url = "https://example.com/training/pull/\(number)"
            return DashboardPR(
                id: url, url: url, number: number, threadId: thread, threadHost: SampleComputer.hostId, threadTitle: titles[thread] ?? "",
                title: title, state: "OPEN", checks: checks, reviewDecision: review, autoMerge: false,
                lastCheckedAt: timestamp(now, minutesAgo: 1))
        }
        func entry(_ id: String, _ thread: String, _ kind: String, _ text: String, minutesAgo: Int) -> HistoryEntry {
            HistoryEntry(
                id: id, threadId: thread, threadHost: SampleComputer.hostId, threadTitle: titles[thread] ?? "",
                at: timestamp(now, minutesAgo: minutesAgo), kind: kind, text: text)
        }
        let prs = [
            pull(128, spike, "Restore the shard counter on resume", checks: "passed", review: "APPROVED"),
            pull(131, loader, "Read two batches ahead in the loader", checks: "passed", review: "APPROVED"),
            pull(133, warmup, "Let a sweep set the warmup length", checks: "pending", review: "REVIEW_REQUIRED"),
        ]
        return MobileDashboard(
            prs: prs,
            history: [
                entry("history-1", restart, "question", "Asked which checkpoint to restart from.", minutesAgo: 4),
                entry("history-2", report, "approval", "Asked to publish the eval report.", minutesAgo: 7),
                entry("history-3", spike, "reply", "Traced the loss spike to a repeated shard.", minutesAgo: 12),
                entry("history-4", loader, "reply", "Cut data waiting to 1.2% of each step.", minutesAgo: 38),
            ], totalPRs: prs.count, moreHistory: false, truncated: false)
    }

    static func plans(now: Date) -> [JSONValue] {
        [
            [
                "id": "plan-restart", "kind": "plan", "title": "Get the run going again", "state": "active", "revision": 3,
                "threadId": .string(restart), "threadTitle": "Restart from the last good checkpoint", "tasks": ["done": 2, "total": 4],
                "at": .string(timestamp(now, minutesAgo: 5)), "text": "Fix the cause first, then restart and watch the first thousand steps.",
                "todos": [
                    ["id": "1", "content": "Find what caused the spike", "status": "completed"],
                    ["id": "2", "content": "Fix the shard counter", "status": "completed"],
                    ["id": "3", "content": "Restart from a good checkpoint", "status": "in_progress"],
                    ["id": "4", "content": "Watch the first 1,000 steps", "status": "pending"],
                ],
            ],
            [
                "id": "plan-warmup", "kind": "plan", "title": "Pick a warmup length", "state": "active", "revision": 1,
                "threadId": .string(warmup), "threadTitle": "Compare warmup schedules", "tasks": ["done": 2, "total": 3],
                "at": .string(timestamp(now, minutesAgo: 21)), "text": "Three short runs on the small model, scored on steadiness.",
                "todos": [
                    ["id": "1", "content": "Warm up over 500 steps", "status": "completed"],
                    ["id": "2", "content": "Warm up over 1,000 steps", "status": "completed"],
                    ["id": "3", "content": "Warm up over 2,000 steps", "status": "in_progress"],
                ],
            ],
            [
                "id": "plan-report", "kind": "plan", "title": "Share the new evals", "state": "active", "revision": 2,
                "threadId": .string(report), "threadTitle": "Publish the eval report", "tasks": ["done": 3, "total": 4],
                "at": .string(timestamp(now, minutesAgo: 8)), "text": "Run every suite, compare with step 40,000, then publish.",
                "todos": [
                    ["id": "1", "content": "Run the eval suites", "status": "completed"],
                    ["id": "2", "content": "Compare with step 40,000", "status": "completed"],
                    ["id": "3", "content": "Write the report", "status": "completed"],
                    ["id": "4", "content": "Publish it", "status": "in_progress"],
                ],
            ],
            [
                "id": "plan-loader", "kind": "plan", "title": "Cut the wait for data", "state": "active", "revision": 1,
                "threadId": .string(loader), "threadTitle": "Speed up the data loader", "tasks": ["done": 3, "total": 4],
                "at": .string(timestamp(now, minutesAgo: 38)), "text": "Measure the wait, read ahead, then measure again.",
                "todos": [
                    ["id": "1", "content": "Measure the wait", "status": "completed"],
                    ["id": "2", "content": "Read two batches ahead", "status": "completed"],
                    ["id": "3", "content": "Measure again", "status": "completed"],
                    ["id": "4", "content": "Merge the fix", "status": "in_progress"],
                ],
            ],
        ]
    }

    static func briefs(now: Date) -> [JSONValue] {
        [
            [
                "id": "brief-spike", "kind": "brief", "title": "Why the loss spiked", "summary": "One data shard was read nine times.",
                "revision": 1, "threadId": .string(spike), "threadTitle": "Find what caused the loss spike",
                "at": .string(timestamp(now, minutesAgo: 12)),
                "text": "The loss jumped at step 48,200 because **one data shard was read nine times**.\n\n- The run restarted an hour earlier\n- The resume code lost its place in the shard list\n- Nothing is wrong with the model or the data itself",
            ],
            [
                "id": "brief-evals", "kind": "brief", "title": "Evals at step 48,000", "summary": "Coding is up 3.1 points; reasoning is flat.",
                "revision": 2, "threadId": .string(report), "threadTitle": "Publish the eval report",
                "at": .string(timestamp(now, minutesAgo: 8)),
                "text": "Compared with step 40,000:\n\n- **Coding** is up 3.1 points\n- **Reasoning** is flat\n- **Writing** is up 0.8 points",
            ],
        ]
    }

    static func timestamp(_ now: Date, minutesAgo: Int = 0) -> String {
        now.addingTimeInterval(-Double(minutesAgo) * 60).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
