package ai.river.pilot.kit

import java.time.Instant
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.JsonTransformingSerializer

@Serializable
data class PullRequestCheck(
    val name: String? = null,
    val state: String? = null,
    val link: String? = null,
    val required: Boolean? = null,
) {
    enum class Result {
        Passed,
        Failed,
        Skipped,
        Pending,
    }

    val result: Result
        get() =
            when (state?.lowercase()) {
                "passed",
                "passing",
                "success" -> Result.Passed
                "failed",
                "failing",
                "failure",
                "error",
                "cancelled",
                "timed_out" -> Result.Failed
                "skipped",
                "neutral" -> Result.Skipped
                else -> Result.Pending
            }
}

/** One malformed optional row must not discard a whole host's dashboard. */
object CheckDetailsSerializer :
    JsonTransformingSerializer<PullRequestCheck>(PullRequestCheck.serializer()) {
    override fun transformDeserialize(element: JsonElement): JsonElement =
        JsonObject(
            (element as? JsonObject).orEmpty().filter { (key, value) ->
                if (key == "required") value == JsonPrimitive(true) || value == JsonPrimitive(false)
                else (value as? JsonPrimitive)?.isString == true
            }
        )
}

private val pullUrl =
    Regex("https://github[.]com/[A-Za-z0-9-]+/([A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)")

/** Only an unambiguous canonical GitHub PR URL may drive a host action. */
fun githubPullRequest(url: String, number: Int? = null): Boolean {
    val match = pullUrl.matchEntire(url) ?: return false
    if (match.groupValues[1] in listOf(".", "..")) return false
    val parsed = match.groupValues[2].toIntOrNull() ?: return false
    return number == null || parsed == number
}

val DashboardPR.mergeObstacle: String?
    get() =
        when {
            !state.equals("open", ignoreCase = true) -> "This pull request is no longer open."
            checkUnavailable -> "Refresh the pull request status before merging."
            statusProblem == PullRequestBadge.Conflicts -> "Resolve merge conflicts before merging."
            isDraft == true -> "A draft cannot be merged."
            mergeQueue == "queued" -> "Already in the merge queue."
            autoMerge -> "Auto-merge is already on."
            checkDetails.orEmpty().any {
                it.required == true && it.result == PullRequestCheck.Result.Failed
            } -> "A required check failed."
            else -> null
        }

enum class MergeMethod(val wire: String, val title: String) {
    Squash("squash", "Squash and merge"),
    Rebase("rebase", "Rebase and merge"),
    Merge("merge", "Create a merge commit"),
}

enum class MergeOutcome(val label: String) {
    Merged("Merged"),
    Queued("Added to the merge queue"),
    Armed("Auto-merge enabled");

    companion object {
        fun decode(reply: JsonElement, url: String): MergeOutcome? {
            val obj = reply as? JsonObject
            val returned = (obj?.get("pr") as? JsonObject)?.get("url") ?: obj?.get("url")
            if (returned != null && returned != JsonPrimitive(url)) return null
            return when (obj?.get("outcome") ?: reply) {
                JsonPrimitive("merged") -> Merged
                JsonPrimitive("queued") -> Queued
                JsonPrimitive("armed") -> Armed
                else ->
                    Merged.takeIf {
                        obj?.get("outcome") == null && obj?.get("merged") == JsonPrimitive(true)
                    }
            }
        }
    }
}

/** The exact dashboard row and both snapshot generations reviewed before confirming. */
data class PullRequestTarget(val row: HostedPR, val sourceGeneration: Int, val ownerGeneration: Int)

data class MergeAttempt(
    val row: HostedPR,
    val pending: Boolean,
    val outcome: MergeOutcome? = null,
    val ownerObservation: Instant? = null,
)

data class CheckLog(
    val lines: List<String>,
    val truncated: Boolean,
    /** The complete host reply, without terminal styling or the viewer's line limits. */
    val copyText: String?,
) {
    companion object {
        private const val MAX_CHARS = 128 * 1024
        private const val MAX_LINES = 2000
        private const val MAX_LINE = 2048
        private val ansi = Regex("\u001b\\[[0-9;?]*[A-Za-z]")

        fun decode(reply: JsonElement, check: String): CheckLog? {
            val obj = reply as? JsonObject
            if (obj?.get("check")?.let { it != JsonPrimitive(check) } == true) return null
            val text =
                (obj?.get("log") ?: obj?.get("text") ?: reply) as? JsonPrimitive ?: return null
            if (!text.isString) return null
            val raw = text.content
            val oversized = raw.length > MAX_CHARS
            var truncated = oversized
            val tail = ansi.replace(raw.takeLast(MAX_CHARS), "").trimEnd('\r', '\n')
            if (tail.isEmpty()) return CheckLog(emptyList(), truncated, null)
            val lines = tail.lines()
            val copyText = if (oversized) null else lines.joinToString("\n")
            if (lines.size > MAX_LINES) truncated = true
            val bounded =
                lines.takeLast(MAX_LINES).map {
                    if (it.length <= MAX_LINE) it
                    else {
                        truncated = true
                        it.take(MAX_LINE) + "…"
                    }
                }
            return CheckLog(bounded, truncated, copyText)
        }
    }
}
