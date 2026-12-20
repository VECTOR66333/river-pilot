package ai.river.pilot.kit

import java.text.Normalizer
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.Locale

enum class PullRequestStage(val title: String) {
    Ready("Ready to merge"),
    Blocked("Blocked"),
    InFlight("In flight"),
}

val DashboardPR.checksResult: String?
    get() = when (checks) {
        "passing" -> "passed"
        "failing" -> "failed"
        else -> checks
    }

val DashboardPR.statusProblem: PullRequestBadge?
    get() = when {
        checkUnavailable -> PullRequestBadge.Unavailable
        mergeable == "CONFLICTING" -> PullRequestBadge.Conflicts
        else -> null
    }

val DashboardPR.stage: PullRequestStage
    get() = when {
        statusProblem != null -> PullRequestStage.Blocked
        mergeQueue == "queued" || autoMerge -> PullRequestStage.InFlight
        checksResult == "failed" || checksResult == "cancelled" ||
            reviewDecision == "CHANGES_REQUESTED" || mergeQueue == "ejected" -> PullRequestStage.Blocked
        isDraft == true || checksResult == "pending" || reviewDecision == "REVIEW_REQUIRED" -> PullRequestStage.InFlight
        else -> PullRequestStage.Ready
    }

enum class PullRequestBadge(val label: String, val tone: Tone = Tone.Plain) {
    Unavailable("Status unavailable", Tone.Bad), Conflicts("Conflicts", Tone.Bad),
    Draft("Draft"), Passing("Checks passed", Tone.Good), Failing("Checks failed", Tone.Bad),
    Cancelled("Checks cancelled", Tone.Bad), Pending("Checks running", Tone.Running),
    Approved("Approved", Tone.Good), ChangesRequested("Changes requested", Tone.Bad), ReviewRequired("Review required"),
    Queued("In merge queue"), Ejected("Removed from merge queue", Tone.Bad), AutoMerge("Auto-merge on");

    enum class Tone { Good, Bad, Running, Plain }
}

val DashboardPR.badges: List<PullRequestBadge>
    get() = if (checkUnavailable) listOf(PullRequestBadge.Unavailable) else listOfNotNull(
        statusProblem,
        PullRequestBadge.Draft.takeIf { isDraft == true },
        when (checksResult) {
            "passed" -> PullRequestBadge.Passing
            "failed" -> PullRequestBadge.Failing
            "cancelled" -> PullRequestBadge.Cancelled
            "pending" -> PullRequestBadge.Pending
            else -> null
        },
        when (reviewDecision) {
            "APPROVED" -> PullRequestBadge.Approved
            "CHANGES_REQUESTED" -> PullRequestBadge.ChangesRequested
            "REVIEW_REQUIRED" -> PullRequestBadge.ReviewRequired
            else -> null
        },
        when (mergeQueue) {
            "queued" -> PullRequestBadge.Queued
            "ejected" -> PullRequestBadge.Ejected
            else -> null
        },
        PullRequestBadge.AutoMerge.takeIf { autoMerge },
    )

val DashboardPR.checksAndReview: List<String> get() = badges.map { it.label }

data class HostedHistory(val hostId: String, val entry: HistoryEntry) {
    val key = ThreadKey(entry.threadHost ?: hostId, entry.threadId)
    val id = "${key.host}/${entry.id}"
    val instant: Instant? = runCatching { Instant.parse(entry.at) }.getOrNull()

    companion object {
        fun merged(entries: List<HostedHistory>): List<HostedHistory> =
            entries.sortedBy { it.hostId }.distinctBy { it.id }
                .sortedWith(compareByDescending<HostedHistory> { it.instant }.thenBy { it.id })

        fun byDay(entries: List<HostedHistory>, zone: ZoneId): Map<LocalDate?, List<HostedHistory>> =
            entries.groupBy { it.instant?.atZone(zone)?.toLocalDate() }
    }
}

data class DashboardMatches(
    val threads: List<ThreadRow>,
    val pullRequests: List<HostedPR>,
    val results: List<HostedHistory>,
    val briefs: List<SearchDocument>,
    val plans: List<SearchDocument>,
) {
    val count: Int get() = threads.size + pullRequests.size + results.size + briefs.size + plans.size
}

val ThreadRow.searchFolder: String?
    get() = thread.cwd.trimEnd('/').substringAfterLast('/').takeIf { it.isNotBlank() }

/** Normalize the cached records once, then do bounded matching locally as the user types. */
class DashboardSearch(
    threads: List<ThreadRow>,
    prs: List<HostedPR>,
    history: List<HostedHistory>,
    private val locale: Locale = Locale.getDefault(),
    val documents: Map<String, HostDocsState> = emptyMap(),
    private val ownerFilter: String? = null,
) {
    fun matchesScope(owner: String?, sources: Map<String, HostDocsState>): Boolean =
        ownerFilter == owner && documents == sources

    private val marks = Regex("\\p{M}+")
    private fun normalized(text: String) =
        Normalizer.normalize(text.lowercase(locale), Normalizer.Form.NFKD).replace(marks, "")

    private val scopedThreads = threads.filter { ownerFilter == null || it.hostId == ownerFilter }
    private val threadTitles = scopedThreads.map { it to listOf(normalized(it.thread.title)) }
    private val placements = scopedThreads.map { it to listOfNotNull(it.warpName, it.searchFolder).map(::normalized) }
    private val owners = threads.associate { it.key to it.thread.title }
    private val briefs = documentIndex(DocSegment.Briefs)
    private val plans = documentIndex(DocSegment.Plans)
    private val pullRequests = prs.filter { ownerFilter == null || it.threadKey.host == ownerFilter }.map { row ->
        row to listOfNotNull(row.pr.title, row.pr.number?.let { "#$it" }, row.pr.threadTitle, owners[row.threadKey]).map(::normalized)
    }
    private val addresses = prs.associate { it.id to normalized(it.pr.url) }
    private val results = history.filter { ownerFilter == null || it.key.host == ownerFilter }
        .map { it to listOf(normalized(it.entry.text), normalized(it.entry.threadTitle)) }

    private fun documentIndex(segment: DocSegment) = documents.searchDocuments(segment, owners)
        .filter { ownerFilter == null || it.ownerId == ownerFilter }
        .map { doc -> IndexedDocument(doc, ::normalized) }

    fun matches(query: String): DashboardMatches {
        val needle = normalized(query.trim())
        fun <T> matching(records: List<Pair<T, List<String>>>, extra: (T) -> Boolean = { false }): List<T> =
            if (needle.isEmpty()) emptyList()
            else records.asSequence().filter { (row, fields) -> fields.any { needle in it } || extra(row) }
                .take(LIMIT).map { it.first }.toList()
        fun documents(records: List<IndexedDocument>) = if (needle.isEmpty()) emptyList()
            else records.asSequence().mapNotNull { it.match(needle) }.take(LIMIT).toList()
        val titled = matching(threadTitles)
        val threads = if (titled.size == LIMIT) titled else
            (titled + matching(placements)).distinctBy { it.key }.take(LIMIT)
        // Words common to every PR address shouldn't crowd out title and owner matches.
        val address = '/' in needle
        return DashboardMatches(
            threads,
            matching(pullRequests) { address && needle in addresses.getValue(it.id) },
            matching(results),
            documents(briefs),
            documents(plans),
        )
    }

    private companion object {
        const val LIMIT = 25
    }
}
