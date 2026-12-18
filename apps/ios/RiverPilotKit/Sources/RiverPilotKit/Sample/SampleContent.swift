import Foundation

/// What the sample computer holds: invented agents making an invented game,
/// Rapids, in which you pilot a ship through rapids, and clearing a crash
/// backlog. It is the website film's example too. It names no real person,
/// company, model or repository.
enum SampleContent {
    static let rocks = "5a000000-0000-4000-8000-000000000001"
    static let captain = "5a000000-0000-4000-8000-000000000002"
    static let music = "5a000000-0000-4000-8000-000000000003"
    static let uploads = "5a000000-0000-4000-8000-000000000004"
    static let playtest = "5a000000-0000-4000-8000-000000000005"
    static let artwork = "5a000000-0000-4000-8000-000000000006"
    static let chief = "5a000000-0000-4000-8000-000000000007"

    static let hitsQuestion = "hits-question"
    static let uploadsApproval = "uploads-approval"
    static let musicTool = "music-3"
    static let mergeNeed = "need-merge-12"
    static let playersNeed = "need-players"
    /// example.com is reserved for examples: a tap reaches a page that says so.
    static let mergeURL = "https://example.com/rapids/pull/12"

    /// A picture of the game the sample's first message carries; the app shows it from its own assets.
    static let gamePicture = Attachment(path: "~/code/rapids/screenshots/rock-6.png", name: "rock-6.png", mediaType: "image/png")

    static let retiredName = "5a000000-0000-4000-8000-0000000000c1"
    static let retiredShipName = "5a000000-0000-4000-8000-0000000000c2"
    static let retiredSideView = "5a000000-0000-4000-8000-0000000000c3"

    private static let rapids = "5a000000-0000-4000-8000-0000000000b1"
    private static let crashes = "5a000000-0000-4000-8000-0000000000b2"

    private static let staff = "5a000000-0000-4000-8000-0000000000b0"

    static let warps = [
        Warp(id: staff, name: "Staff", color: 0), Warp(id: rapids, name: "Rapids", color: 1), Warp(id: crashes, name: "Crash backlog", color: 4),
    ]

    static let models = ModelList(
        models: [
            ModelOption(id: "sample-large", owner: "sample", efforts: ["low", "medium", "high"], contextWindows: [200_000]),
            ModelOption(id: "sample-fast", owner: "sample", efforts: ["low", "medium"], contextWindows: [200_000]),
        ], defaultModel: "sample-large", defaultEffort: "medium")

    static func threads(now: Date) -> [RiverPilotThread] {
        func thread(_ id: String, _ title: String, _ status: ThreadStatus, unread: Bool = false, warp: String?, minutesAgo: Int) -> RiverPilotThread {
            RiverPilotThread(
                id: id, title: title, cwd: "~/code/rapids", model: models.defaultModel, effort: models.defaultEffort,
                lastUsedAt: timestamp(now, minutesAgo: minutesAgo), status: status, unread: unread, warp: warp)
        }
        var chiefOfStaff = thread(chief, "Chief of Staff", .idle, warp: staff, minutesAgo: 9)
        chiefOfStaff.delegate = true
        var threads = [
            chiefOfStaff,
            thread(captain, "Captain: Rapids", .waiting, unread: true, warp: rapids, minutesAgo: 4),
            thread(rocks, "Ship and rocks", .idle, unread: true, warp: rapids, minutesAgo: 12),
            thread(music, "Music", .running, warp: rapids, minutesAgo: 1),
            thread(playtest, "Playtest", .idle, warp: rapids, minutesAgo: 38),
            thread(uploads, "Uploads that time out", .waiting, unread: true, warp: crashes, minutesAgo: 7),
            thread(artwork, "Artwork", .idle, warp: rapids, minutesAgo: 175),
        ]
        for index in threads.indices { threads[index].position = index }
        return threads
    }

    /// The archive at the list's foot: finished work, some of it months old.
    /// `SampleHost` adds these to its snapshot's `threads` to show it.
    static func retired(now: Date) -> [RiverPilotThread] {
        let day = 24 * 60
        func thread(_ id: String, _ title: String, warp: String?, daysAgo: Int) -> RiverPilotThread {
            RiverPilotThread(
                id: id, title: title, cwd: "~/code/rapids", model: models.defaultModel, effort: models.defaultEffort,
                placement: .retired, position: nil, lastUsedAt: timestamp(now, minutesAgo: daysAgo * day), warp: warp)
        }
        return [
            thread(retiredShipName, "Name the ship", warp: rapids, daysAgo: 3),
            thread(retiredName, "Pick a name for the game", warp: nil, daysAgo: 40),
            thread(retiredSideView, "Try a side view", warp: rapids, daysAgo: 75),
        ]
    }

    /// Every thread's transcript, oldest first, dated back from `now`.
    static func transcripts(now: Date) -> [String: [Item]] {
        var seq = 0
        func item(
            _ thread: String, _ id: String, _ kind: ItemKind, _ text: String = "", minutesAgo: Int, state: ItemState = .complete,
            request: ItemRequest? = nil, tool: ToolCall? = nil, attachments: [Attachment]? = nil
        ) -> Item {
            seq += 1
            let at = timestamp(now, minutesAgo: minutesAgo)
            return Item(
                id: id, seq: seq, threadId: thread, kind: kind, text: text, state: state, request: request, tool: tool, at: at,
                doneAt: state == .complete ? at : nil, notification: kind == .assistant ? true : nil, display: "reply",
                attachments: attachments)
        }
        func shell(_ command: String, output: String? = nil) -> ToolCall {
            ToolCall(name: "bash", arguments: ["command": .string(command)], output: output)
        }
        let question = "How many rocks can the ship hit before it sinks?"
        return [
            rocks: [
                item(rocks, "rocks-1", .user, "Sometimes the ship sails straight through a rock. Find out why.", minutesAgo: 31,
                    attachments: [gamePicture]),
                item(rocks, "rocks-2", .reasoning, "Replay the crashes first, then check how a hit is found.", minutesAgo: 30),
                item(rocks, "rocks-3", .tool, minutesAgo: 28, tool: shell("npm test -- rocks", output: "slow ship   hits rock\nfast ship   passes through rock 6")),
                item(rocks, "rocks-4", .tool, minutesAgo: 19, tool: shell("npm run replay -- --speed max", output: "18 px a frame, rock 12 px wide")),
                item(
                    rocks, "rocks-5", .assistant,
                    """
                    Fast ships skipped the rock. At top speed the ship moves **18 pixels** a frame, more than a rock is wide, so it passed through.

                    - Only the fastest stretches miss
                    - At slow speeds every rock hits
                    - The fix checks the whole path of each frame

                    ```js
                    // ship.js
                    const rock = rocks.find(r => r.crosses(from, to))
                    ```

                    The fix is ready as a pull request, with a test that sails at top speed.
                    """, minutesAgo: 12),
            ],
            captain: [
                item(captain, "captain-1", .user, "Make a game where you pilot a ship.", minutesAgo: 9),
                item(
                    captain, "captain-2", .assistant,
                    """
                    You can play it now: the ship steers through the rapids. One choice is yours:

                    | Hits | Feel | Suits |
                    | --- | --- | --- |
                    | Three | A challenge | Older players |
                    | Unlimited | Relaxed | Young kids |

                    I would give three.
                    """, minutesAgo: 5),
                item(
                    captain, hitsQuestion, .question, question, minutesAgo: 4, state: .pending,
                    request: ItemRequest(
                        id: hitsQuestion, question: true,
                        questions: [
                            Question(id: hitsQuestion, question: question, options: ["Three hits", "Unlimited hits"], multiple: false)
                        ])),
            ],
            music: [
                item(music, "music-1", .user, "Add music, and a splash when the ship hits a rock.", minutesAgo: 22),
                item(music, "music-2", .assistant, "The theme and the splash are done. The oars are next.", minutesAgo: 6),
                item(music, musicTool, .tool, minutesAgo: 1, state: .running, tool: shell("npm run sounds -- oars")),
            ],
            uploads: [
                item(uploads, "store-1", .user, "Uploads over 50 MB time out. Fix it, and deploy when it’s ready.", minutesAgo: 26),
                item(
                    uploads, "store-2", .assistant,
                    """
                    Large files now upload in parts:

                    | File | Before | After |
                    | --- | --- | --- |
                    | 50 MB | Timed out | 9 s |
                    | 500 MB | Timed out | 1 min |
                    | 2 GB | Timed out | 4 min |

                    Deploying it needs your OK.
                    """, minutesAgo: 8),
                item(
                    uploads, uploadsApproval, .approval, "npm run deploy -- uploads", minutesAgo: 7, state: .pending,
                    request: ItemRequest(id: uploadsApproval, question: false)),
            ],
            playtest: [
                item(playtest, "playtest-1", .user, "Play it through ten times and tell me where it gets hard.", minutesAgo: 74),
                item(playtest, "playtest-2", .tool, minutesAgo: 52, tool: shell("npm run playtest -- --runs 10", output: "reached the sea 7 of 10\nmost crashes at bend 3")),
                item(playtest, "playtest-3", .assistant, "The ship reached the sea **7 times in 10**. Most crashes are at the third bend, where the rocks are closest.", minutesAgo: 38),
            ],
            chief: [
                item(chief, "chief-1", .user, "Where does everything stand?", minutesAgo: 11),
                item(chief, "chief-2", .assistant, "**Where things stand.**\n\n- **Rapids:** seven threads on it; the ship already steers\n- **Crash backlog:** the upload fix is ready; the other three are being traced\n\nTwo things wait on you: **Captain: Rapids** asks how many rocks the ship can hit, and **Uploads that time out** needs your OK to deploy.", minutesAgo: 9),
            ],
            artwork: [
                item(artwork, "artwork-1", .user, "Draw the ship and the rapids.", minutesAgo: 181),
                item(artwork, "artwork-2", .assistant, "**Artwork**\n\n- A small wooden ship with a white sail\n- Blue water, white where it meets the rocks\n- Green banks and pine trees", minutesAgo: 175),
            ],
        ]
    }

    /// What waits on the user that is neither a question nor an approval:
    /// a pull request ready to merge, and something to do by hand.
    static func needs(now: Date) -> [NeedRow] {
        [
            NeedRow(
                id: mergeNeed, kind: "pr_approval", title: "Merge the rock fix", url: mergeURL, threadId: rocks,
                threadTitle: "Ship and rocks", since: timestamp(now, minutesAgo: 11), version: "1",
                declaredKind: "pr_approval", context: "Checks passed and the review is in. Fast ships hit rocks with this fix.", priority: "p1",
                pr: NeedPullRequest(
                    url: mergeURL, number: 12, title: "Hit rocks at top speed", state: "OPEN", isDraft: false,
                    checks: "passed", reviewDecision: "APPROVED", readyToMerge: true)),
            NeedRow(
                id: playersNeed, kind: "decision", title: "Ask five people to play it", threadId: playtest,
                threadTitle: "Playtest", since: timestamp(now, minutesAgo: 36), version: "1", declaredKind: "action",
                action: "Ask five people to play it", priority: "p3",
                body: "The playtest reaches the sea 7 times in 10. Real players find what it misses.\n\n1. Ask five people to play it\n2. Note where each one crashes\n3. Mark this done"),
        ]
    }

    static func dashboard(now: Date) -> MobileDashboard {
        let titles = Dictionary(uniqueKeysWithValues: threads(now: now).map { ($0.id, $0.title) })
        func pull(_ number: Int, _ thread: String, _ title: String, checks: String, review: String) -> DashboardPR {
            // example.com is reserved for examples: a tap reaches a page that says so.
            let url = "https://example.com/rapids/pull/\(number)"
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
            pull(12, rocks, "Hit rocks at top speed", checks: "passed", review: "APPROVED"),
            pull(14, uploads, "Upload large files in parts", checks: "passed", review: "APPROVED"),
            pull(15, music, "Add music and a splash", checks: "pending", review: "REVIEW_REQUIRED"),
        ]
        return MobileDashboard(
            prs: prs,
            history: [
                entry("history-1", captain, "question", "Asked how many rocks the ship can hit.", minutesAgo: 4),
                entry("history-2", uploads, "approval", "Asked to deploy the upload fix.", minutesAgo: 7),
                entry("history-3", rocks, "reply", "Found why fast ships passed through rocks.", minutesAgo: 12),
                entry("history-4", playtest, "reply", "Reached the sea 7 times in 10.", minutesAgo: 38),
            ], totalPRs: prs.count, moreHistory: false, truncated: false)
    }

    static func plans(now: Date) -> [JSONValue] {
        [
            [
                "id": "plan-game", "kind": "plan", "title": "Make Rapids", "state": "active", "revision": 3,
                "threadId": .string(captain), "threadTitle": "Captain: Rapids", "tasks": ["done": 2, "total": 4],
                "at": .string(timestamp(now, minutesAgo: 5)), "text": "A ship, rapids with rocks in them and the sea to reach, then test it.",
                "todos": [
                    ["id": "1", "content": "Draw the ship and rapids", "status": "completed"],
                    ["id": "2", "content": "Make the ship steer", "status": "completed"],
                    ["id": "3", "content": "Choose how many hits", "status": "in_progress"],
                    ["id": "4", "content": "Sail it to the sea", "status": "pending"],
                ],
            ],
            [
                "id": "plan-music", "kind": "plan", "title": "Give it sound", "state": "active", "revision": 1,
                "threadId": .string(music), "threadTitle": "Music", "tasks": ["done": 2, "total": 3],
                "at": .string(timestamp(now, minutesAgo: 21)), "text": "A short theme, a splash for each rock and the sound of oars.",
                "todos": [
                    ["id": "1", "content": "Write the theme", "status": "completed"],
                    ["id": "2", "content": "Make the splash", "status": "completed"],
                    ["id": "3", "content": "Make the oars", "status": "in_progress"],
                ],
            ],
            [
                "id": "plan-store", "kind": "plan", "title": "Stop uploads timing out", "state": "active", "revision": 2,
                "threadId": .string(uploads), "threadTitle": "Uploads that time out", "tasks": ["done": 3, "total": 4],
                "at": .string(timestamp(now, minutesAgo: 8)), "text": "Find where uploads stop, send large files in parts, then deploy.",
                "todos": [
                    ["id": "1", "content": "Find where they stop", "status": "completed"],
                    ["id": "2", "content": "Upload in parts", "status": "completed"],
                    ["id": "3", "content": "Test a 2 GB file", "status": "completed"],
                    ["id": "4", "content": "Deploy it", "status": "in_progress"],
                ],
            ],
            [
                "id": "plan-playtest", "kind": "plan", "title": "Make the rapids fair", "state": "active", "revision": 1,
                "threadId": .string(playtest), "threadTitle": "Playtest", "tasks": ["done": 3, "total": 4],
                "at": .string(timestamp(now, minutesAgo: 38)), "text": "Play it, find where it is too hard, then play again.",
                "todos": [
                    ["id": "1", "content": "Play it ten times", "status": "completed"],
                    ["id": "2", "content": "Find the hardest bend", "status": "completed"],
                    ["id": "3", "content": "Move a rock aside", "status": "completed"],
                    ["id": "4", "content": "Merge the fix", "status": "in_progress"],
                ],
            ],
        ]
    }

    static let hitsBrief = "brief-hits"

    /// A rich brief: a page the agent laid out, with the decision its thread waits on.
    static let hitsBriefHTML = """
        <!DOCTYPE html>
        <html>
        <head>
        <style>
          body { font: -apple-system-body; line-height: 1.45; }
          h1 { font-size: 1.4em; margin: 0 0 4px; }
          .lede { opacity: 0.7; margin: 0 0 18px; }
          .pair { display: flex; gap: 10px; margin: 14px 0; }
          .option { flex: 1; border: 1px solid rgba(128, 128, 128, 0.35); border-radius: 14px; padding: 12px; }
          .option h2 { font-size: 1em; margin: 0 0 6px; }
          .figure { font-size: 1.5em; font-weight: 700; }
          .label { font-size: 0.8em; opacity: 0.65; }
          .bar { height: 6px; border-radius: 3px; background: rgba(128, 128, 128, 0.22); margin-top: 10px; overflow: hidden; }
          .bar span { display: block; height: 100%; background: currentColor; opacity: 0.6; }
          table { border-collapse: collapse; width: 100%; margin: 14px 0; }
          th, td { text-align: left; padding: 7px 4px; border-bottom: 1px solid rgba(128, 128, 128, 0.25); }
        </style>
        </head>
        <body>
          <h1>How many rocks the ship can hit</h1>
          <p class="lede">The ship steers through the rapids. One choice is left.</p>
          <div class="pair">
            <div class="option">
              <h2>Three hits</h2>
              <div class="figure">7 in 10</div>
              <div class="label">reach the sea</div>
              <div class="bar"><span style="width: 70%"></span></div>
            </div>
            <div class="option">
              <h2>Unlimited</h2>
              <div class="figure">10 in 10</div>
              <div class="label">reach the sea</div>
              <div class="bar"><span style="width: 100%"></span></div>
            </div>
          </div>
          <table>
            <tr><th>Hits</th><th>Feel</th><th>Suits</th></tr>
            <tr><td>Three</td><td>A challenge</td><td>Older players</td></tr>
            <tr><td>Unlimited</td><td>Relaxed</td><td>Young kids</td></tr>
          </table>
          <p>With three hits every bend matters, and a good run feels earned. Unlimited hits means every player reaches the sea.</p>
          <section data-rp-questions>
            <p><strong>How many rocks can the ship hit before it sinks?</strong></p>
            <ul><li>Three hits</li><li>Unlimited hits</li></ul>
            <script type="application/json">
            {"id": "hits-question", "questions": [{"id": "hits-question", "question": "How many rocks can the ship hit before it sinks?",
              "options": ["Three hits", "Unlimited hits"], "recommendation": "Three hits"}]}
            </script>
          </section>
        </body>
        </html>
        """

    static func briefs(now: Date) -> [JSONValue] {
        [
            [
                "id": .string(hitsBrief), "kind": "brief", "title": "How many rocks the ship can hit",
                "summary": "Three makes it a challenge. Unlimited is easier for kids.",
                "revision": 1, "threadId": .string(captain), "threadTitle": "Captain: Rapids",
                "at": .string(timestamp(now, minutesAgo: 4)),
                "text": "The ship steers through the rapids. One choice is left.\n\n| Hits | Feel | Suits |\n| --- | --- | --- |\n| Three | A challenge | Older players |\n| Unlimited | Relaxed | Young kids |\n\nWith three hits every bend matters, and a good run feels earned. Unlimited hits means every player reaches the sea.\n\n**How many rocks can the ship hit before it sinks?**\n\n- Three hits\n- Unlimited hits",
                "html": .string(hitsBriefHTML),
            ],
            [
                "id": "brief-rocks", "kind": "brief", "title": "Why the ship missed rocks", "summary": "Fast ships skipped the rock.",
                "revision": 1, "threadId": .string(rocks), "threadTitle": "Ship and rocks",
                "at": .string(timestamp(now, minutesAgo: 12)),
                "text": "The ship sailed through rocks because **fast frames skipped them**.\n\n- At top speed it moves 18 pixels a frame\n- A rock is 12 pixels wide\n- Nothing is wrong with the rocks themselves",
            ],
            [
                "id": "brief-playtest", "kind": "brief", "title": "Playtest results", "summary": "7 runs in 10 reach the sea.",
                "revision": 2, "threadId": .string(playtest), "threadTitle": "Playtest",
                "at": .string(timestamp(now, minutesAgo: 38)),
                "text": "Ten runs through the rapids:\n\n- **7** reached the sea\n- **3** crashed, most at the third bend\n- A rock there is being moved aside",
            ],
        ]
    }

    static func timestamp(_ now: Date, minutesAgo: Int = 0) -> String {
        now.addingTimeInterval(-Double(minutesAgo) * 60).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
