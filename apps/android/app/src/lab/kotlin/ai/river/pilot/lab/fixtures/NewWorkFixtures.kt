package ai.river.pilot.lab.fixtures

import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemRequest
import ai.river.pilot.kit.ItemState
import ai.river.pilot.kit.Need
import ai.river.pilot.kit.NeedPR
import ai.river.pilot.kit.NeedsList
import ai.river.pilot.kit.NewThreadOptions
import ai.river.pilot.kit.Question
import ai.river.pilot.kit.RemoteFolder
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.TranscriptState
import ai.river.pilot.ui.NewMessagePanel

internal class NewWorkExample(val id: String, longText: Boolean) {
    val offline = id == "offline-new"
    private val multiple = id == "targets" || id == "change-target"
    private val source = threadHost(longText, limited = id == "new-limited", online = !offline)
    private val snapshot = checkNotNull(source.snapshot)
    val hosts =
        if (!multiple) listOf(source)
        else
            listOf(
                source,
                source.copy(
                    id = "office",
                    snapshot =
                        snapshot.copy(
                            threads =
                                snapshot.threads.map {
                                    it.copy(id = "office-${it.id}", cwd = "/other/code")
                                },
                            items = emptyList(),
                        ),
                ),
            )
    val recipient = if (id == "redirect") ThreadKey(source.id, "restart") else null
    val options =
        NewThreadOptions(
            host = source.id,
            warp = "training".takeIf { id == "new-in-warp" },
            cwd =
                when {
                    multiple -> "/first/repo"
                    id == "target-folder" -> "/projects/repo-79"
                    else -> null
                },
            createWorktree = multiple || id in setOf("new-draft", "redirect", "new-failed"),
        )
    val text =
        when {
            longText ->
                "Überprüfe die Änderungen für den nächsten Trainingslauf. Compare the validation curves and summarize the cost of each option."
            options.createWorktree -> "Check the changes"
            id == "new-attached" -> "Review these notes."
            else -> ""
        }
    val panel =
        when (id) {
            "new-computer",
            "targets" -> NewMessagePanel.Computers
            "change-target" -> NewMessagePanel.ChangeComputer(hosts.last().id)
            "new-warp" -> NewMessagePanel.Warps
            "workspace" -> NewMessagePanel.Recent
            "folder-browser" -> NewMessagePanel.Browse(folder("/code"))
            "browse-long" -> NewMessagePanel.Browse(folder("/projects"), firstIndex = 79)
            "browse-child" -> NewMessagePanel.Browse(folder("/projects/repo-79"))
            "new-model" -> NewMessagePanel.Models
            else -> null
        }

    fun folder(path: String?): RemoteFolder {
        val root = path ?: if (id == "browse-long" || id == "browse-child") "/projects" else "/code"
        val names =
            when (root) {
                "/" -> listOf("code", "projects")
                "/code" -> listOf("training", "evals", "reports")
                "/projects",
                "/projects/repo-79" -> List(80) { "repo-$it" }
                else -> if (root.count { it == '/' } < 4) listOf("src", "tests") else emptyList()
            }
        return RemoteFolder(
            root,
            names.map { name ->
                RemoteFolder.Entry(
                    name,
                    "${root.trimEnd('/')}/$name",
                    root != "/" && root != "/code/training",
                )
            },
        )
    }
}

internal class InboxExample(longText: Boolean) {
    private val base = threadHost(longText)
    private val snapshot = checkNotNull(base.snapshot)
    private val prompt =
        if (longText)
            "Welchen Kontrollpunkt sollen wir für den nächsten Trainingslauf verwenden, nachdem wir die Validierungskurve überprüft haben?"
        else "Which checkpoint should the run restart from?"
    private val items =
        listOf(
            Item(
                id = "report-approval",
                threadId = "report",
                kind = ItemKind.Approval,
                text = "python tools/publish.py reports/step-48000.html",
                state = ItemState.Pending,
                at = threadTime.minusSeconds(7 * 60).toString(),
            ),
            Item(
                id = "restart-question",
                threadId = "restart",
                kind = ItemKind.Question,
                text = prompt,
                state = ItemState.Pending,
                at = threadTime.minusSeconds(4 * 60).toString(),
                request =
                    ItemRequest(
                        "restart",
                        question = true,
                        questions =
                            listOf(
                                Question(
                                    "checkpoint",
                                    prompt,
                                    listOf("Step 48,000", "Step 46,000, to be safe"),
                                )
                            ),
                    ),
            ),
        )
    val pr =
        HostedPR(
            base.id,
            threadPullRequests(base)
                .getValue(ThreadKey(base.id, "spike"))
                .copy(
                    title = "Restore the shard counter on resume",
                    checks = "passed",
                    reviewDecision = "APPROVED",
                ),
        )
    private val cards =
        listOf(
            Need(
                id = "merge",
                kind = "pr_approval",
                title = "Merge the shard counter fix",
                threadId = pr.pr.threadId,
                threadTitle = pr.pr.threadTitle,
                priority = "p1",
                context = "Checks passed and the review is in. The run restarts from this fix.",
                since = threadTime.minusSeconds(11 * 60).toString(),
                pr = NeedPR(pr.pr.url, pr.pr.number, checks = pr.pr.checks, readyToMerge = true),
            ),
            Need(
                id = "budget",
                kind = "action",
                declaredKind = "action",
                priority = "p3",
                threadId = "loader",
                threadTitle = checkNotNull(base.thread("loader")).title,
                action = "Raise the eval budget",
                title = "Raise the eval budget for this week",
                context = "The longer sweep needs about 40 more GPU hours.",
                body =
                    "1. Open the team's budget page\n2. Raise this week's eval budget\n3. Mark this done",
                since = threadTime.minusSeconds(36 * 60).toString(),
            ),
        )
    val allIds = (items.map { it.id } + cards.map { it.id }).toSet()

    fun host(done: Set<String>): HostState =
        base.copy(snapshot = snapshot.copy(items = items.filterNot { it.id in done }))

    fun needs(done: Set<String>, dismissed: Set<String>) =
        mapOf(
            base.id to
                NeedsList(
                    cards
                        .filterNot { it.id in done }
                        .map { it.copy(dismissed = it.id in dismissed) }
                )
        )

    fun transcript(key: ThreadKey): TranscriptState {
        val history =
            when (key.thread) {
                "restart" ->
                    listOf(
                        "Did we lose anything?",
                        "Only the steps after the spike. Every checkpoint before it is safe.",
                        "Once the loader fix is in, restart the run.",
                        """
                        The fix is in. Two checkpoints are from before the spike:

                        | Checkpoint | Loss | To redo |
                        | --- | --- | --- |
                        | Step 48,000 | 2.31 | 40 min |
                        | Step 46,000 | 2.34 | 7 hours |

                        I would take 48,000. The choice is yours.
                        """
                            .trimIndent(),
                    )
                "report" -> listOf("Prepare the eval report.", "The report is ready to publish.")
                "spike" ->
                    listOf(
                        "Find what caused the loss spike.",
                        "The shard counter was reset on resume. The fix passed the tests.",
                    )
                else ->
                    listOf(
                        "How much will the sweep cost?",
                        "The full sweep needs about 40 more GPU hours.",
                    )
            }
        return TranscriptState(
            items =
                history.mapIndexed { index, text ->
                    Item(
                        "message-$index",
                        threadId = key.thread,
                        state = ItemState.Complete,
                        text = text,
                        kind = if (index % 2 == 0) ItemKind.User else ItemKind.Assistant,
                    )
                } + items.filter { it.threadId == key.thread },
            loaded = true,
        )
    }
}
