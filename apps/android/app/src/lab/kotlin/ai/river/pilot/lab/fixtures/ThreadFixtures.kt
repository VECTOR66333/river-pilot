package ai.river.pilot.lab.fixtures

import ai.river.pilot.kit.Capabilities
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemState
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.ThreadIndicator
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.TranscriptState
import ai.river.pilot.kit.Warp
import java.time.Instant

internal val threadTime: Instant = Instant.parse("2026-01-15T12:00:00Z")

internal fun threadHost(
    longText: Boolean = false,
    limited: Boolean = false,
    online: Boolean = true,
): HostState {
    val warps =
        listOf(
            Warp("staff", "Staff", 0),
            Warp(
                "training",
                if (longText) "Überprüfung der Trainingsläufe mit mehreren Kontrollpunkten"
                else "Training run",
                4,
            ),
            Warp("evals", "Evals", 2),
        )
    fun row(
        id: String,
        title: String,
        minutes: Long,
        warp: String? = null,
        status: ThreadStatus = ThreadStatus.Idle,
    ) =
        RiverPilotThread(
            id,
            title,
            "/projects/training",
            "sample-large",
            placement = if (minutes >= 1440) Placement.Retired else Placement.Active,
            lastUsedAt = threadTime.minusSeconds(minutes * 60).toString(),
            status = status,
            unread = status == ThreadStatus.Waiting || id == "spike",
            warp = warp,
            delegate = id == "chief",
            runningTools = if (status == ThreadStatus.Running) listOf("bash") else null,
        )
    val threads =
        listOf(
                row("chief", "Chief of Staff", 9, "staff")
                    .copy(
                        indicator =
                            ThreadIndicator(
                                persistent = true,
                                tick = true,
                                sleepUntil = threadTime.plusSeconds(3600).toString(),
                            )
                    ),
                row(
                    "restart",
                    "Restart from the last good checkpoint",
                    4,
                    "training",
                    ThreadStatus.Waiting,
                ),
                row(
                    "spike",
                    if (longText)
                        "Investigate the sudden increase in validation loss across the distributed training run"
                    else "Find what caused the loss spike",
                    12,
                    "training",
                ),
                row("warmup", "Compare warmup schedules", 1, "training", ThreadStatus.Running),
                row("report", "Publish the eval report", 7, "evals", ThreadStatus.Waiting),
                row("loader", "Speed up the data loader", 38, "evals", ThreadStatus.Failed)
                    .copy(unread = true),
                row("notes", "Weekly run notes", 75)
                    .copy(indicator = ThreadIndicator(privateThread = true)),
                row("sweep", "Sweep the learning rate", 1440),
                row("tokenizer", "Retrain the tokenizer", 1440 * 30),
                row("baseline", "Reproduce the baseline", 1440 * 65),
            )
            .mapIndexed { index, thread -> thread.copy(position = index) }
    val items =
        listOf(
            Item(
                "restart-question",
                threadId = "restart",
                kind = ItemKind.Question,
                text = "Which checkpoint should I use?",
                state = ItemState.Pending,
            ),
            Item(
                "report-approval",
                threadId = "report",
                kind = ItemKind.Approval,
                text = "publish-report --latest",
                state = ItemState.Pending,
            ),
        )
    val capabilities =
        Capabilities(
            commands = true,
            newThreads = true,
            models = true,
            modelSettings = true,
            documents = true,
            placementEdits = true,
            placementUndo = true,
            attachments = !limited,
            warpEdits = !limited,
            rootWarpMoves = !limited,
            titleEdits = !limited,
        )
    return HostState(
        "studio",
        if (longText) "Studio Mac — Entwicklungsumgebung für verteiltes Training" else "Studio Mac",
        online,
        lastSeen = threadTime.minusSeconds(120).toEpochMilli(),
        snapshot =
            Snapshot(
                threads,
                items,
                emptyList(),
                emptyMap(),
                warps = warps,
                capabilities = capabilities,
            ),
        warps = warps,
        syncGeneration = 1,
    )
}

internal fun secondaryComputer(): HostState {
    val host = threadHost()
    val snapshot = checkNotNull(host.snapshot)
    val run =
        snapshot.threads
            .first { it.id == "warmup" }
            .copy(id = "timing", title = "Measure training throughput", warp = null)
    return host.copy(
        id = "portable",
        name = "Work laptop",
        warps = emptyList(),
        snapshot = snapshot.copy(threads = listOf(run), items = emptyList(), warps = emptyList()),
    )
}

internal fun threadPullRequests(host: HostState): Map<ThreadKey, DashboardPR> =
    mapOf("spike" to 128, "warmup" to 129, "loader" to 130)
        .mapNotNull { (id, number) ->
            val row = host.thread(id) ?: return@mapNotNull null
            ThreadKey(host.id, id) to
                DashboardPR(
                    "pr-$number",
                    "https://github.com/example/training/pull/$number",
                    number,
                    threadId = id,
                    threadTitle = row.title,
                    title = row.title,
                    state = "open",
                    checks = if (row.isRunning) "pending" else "passing",
                    autoMerge = false,
                )
        }
        .toMap()

internal fun threadPeek(host: HostState, key: ThreadKey): TranscriptState {
    val request = host.snapshot?.items?.firstOrNull { it.threadId == key.thread }
    val items =
        when {
            request != null -> listOf(request)
            key.thread == "spike" ->
                listOf(
                    Item(
                        "prompt",
                        threadId = key.thread,
                        kind = ItemKind.User,
                        state = ItemState.Complete,
                        text = "Loss jumped around step 48,200 last night. Find out why.",
                    ),
                    Item(
                        "work",
                        threadId = key.thread,
                        kind = ItemKind.Tool,
                        state = ItemState.Complete,
                        text = "Read the log",
                    ),
                    Item(
                        "result",
                        threadId = key.thread,
                        kind = ItemKind.Assistant,
                        state = ItemState.Complete,
                        text =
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
                            """
                                .trimIndent(),
                    ),
                )
            else ->
                listOf(
                    Item(
                        "prompt",
                        threadId = key.thread,
                        kind = ItemKind.User,
                        state = ItemState.Complete,
                        text = host.thread(key.thread)?.title.orEmpty(),
                    )
                )
        }
    return TranscriptState(items, loaded = true)
}
