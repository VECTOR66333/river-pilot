package ai.river.pilot.kit

import java.util.Locale
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class DashboardSearchParityTest {
    private fun row(host: String, title: String, warp: String? = null, path: String = "") =
        ThreadRow(host, host, true, thread("owner", title).copy(cwd = path), Attention.Idle, warp)

    private val pr =
        HostedPR(
            "a",
            DashboardPR(
                id = "id",
                url = "https://github.com/team/project/pull/128",
                number = 128,
                threadId = "owner",
                threadHost = "b",
                threadTitle = "Lóss history",
                title = "Repair cache",
                state = "open",
                autoMerge = false,
            ),
        )

    @Test
    fun pullRequestsMatchOwnerAndSlashQueriesWithoutMatchingTheWholeForge() {
        val index =
            DashboardSearch(
                listOf(row("a", "Unrelated"), row("b", "Renamed")),
                listOf(pr),
                emptyList(),
                Locale.US,
            )
        for (query in
            listOf("LOSS", "Renamed", "#１２８", "128", "repair", "Team/Project", " ${pr.pr.url} ")) {
            assertEquals(listOf(pr), index.matches(query).pullRequests, query)
        }
        for (query in listOf("Unrelated", "github", "pull", "project", "  ")) {
            assertTrue(index.matches(query).pullRequests.isEmpty(), query)
        }
    }

    @Test
    fun directTitlesPrecedeWarpAndFolderMatchesEvenAtTheLimit() {
        val folder = row("folder", "A", path = "/private/Ｒéstárt///")
        val warp = row("warp", "B", warp = "Restart")
        val both = row("title", "Restart here", warp = "Restart", path = "/Restart")
        val rows = listOf(folder, warp) + List(30) { row("$it", "Unrelated", "Restart") } + both
        val index = DashboardSearch(rows, emptyList(), emptyList())
        val hits = index.matches("restart").threads
        assertEquals(25, hits.size)
        assertEquals(listOf(both, folder, warp), hits.take(3))
        assertEquals(25, hits.distinctBy { it.key }.size)
        assertEquals(0, index.matches("private").count)
    }

    @Test
    fun ownerTitlesAreScopedByComputerAndDocumentIdentityIncludesKindAndRevision() {
        val plan =
            PlanSummary(
                "same",
                "Run again",
                summary = "Resume jobs",
                threadId = "owner",
                revision = 7.0,
            )
        val brief =
            BriefSummary(
                "same",
                "Why the loss spiked",
                threadId = "owner",
                at = "2026-01-01T12:00:00Z",
            )
        val docs =
            mapOf(
                "a" to HostDocsState(plans = listOf(plan), briefs = listOf(brief)),
                "b" to
                    HostDocsState(
                        plans = listOf(plan.copy(revision = 9.0)),
                        briefs = listOf(brief.copy(at = "2026-02-03T10:00:00Z")),
                    ),
            )
        val index =
            DashboardSearch(
                listOf(row("a", "Restart"), row("b", "Analysis")),
                emptyList(),
                emptyList(),
                documents = docs,
            )
        val hits = index.matches("restart")
        assertEquals(3, hits.count)
        assertEquals("a", hits.plans.single().hostId)
        assertEquals(7.0, hits.plans.single().card.revision)
        assertEquals("Restart", hits.briefs.single().card.thread)
        assertEquals(brief.at, hits.briefs.single().card.at)
        assertNull(hits.briefs.single().snippet)
        assertEquals(listOf("b", "a"), index.matches("loss").briefs.map { it.hostId })
        assertEquals(2, index.matches("resume").plans.size)
        assertEquals(2, index.matches("run again").plans.size)
        assertEquals(0, index.matches(" ").count)
    }

    @Test
    fun linkedCopiesMatchTheOwnerOnceAndOpenThroughAnAvailableSource() {
        val brief = BriefSummary("report", "Report", host = "b", threadId = "owner")
        val source = HostDocsState(briefs = listOf(brief))
        val owners =
            mapOf(ThreadKey("a", "owner") to "Unrelated", ThreadKey("b", "owner") to "Analysis")
        val copy = mapOf("a" to source).searchDocuments(DocSegment.Briefs, owners).single()
        assertEquals("a", copy.hostId)
        assertEquals("b", copy.ownerId)
        assertEquals("Analysis", copy.card.thread)
        val both = mapOf("a" to source, "b" to source).searchDocuments(DocSegment.Briefs, owners)
        assertEquals(copy.copy(hostId = "b"), both.single())
    }

    @Test
    fun selectedComputerFiltersOwnersBeforeLimitingHitsAndRetainsTheReplicaSource() {
        val other = List(30) { BriefSummary("other-$it", "Report $it", host = "a") }
        val copy = BriefSummary("report", "Report", host = "b", threadId = "owner")
        val plan = PlanSummary("plan", "Report plan", host = "b", threadId = "owner")
        val sources = mapOf("a" to HostDocsState(briefs = other + copy, plans = listOf(plan)))
        fun search(owner: String) =
            DashboardSearch(
                listOf(row("a", "Unrelated"), row("b", "Analysis")),
                listOf(pr),
                emptyList(),
                documents = sources,
                ownerFilter = owner,
            )
        val a = search("a")
        assertEquals(25, a.matches("report").briefs.size)
        assertTrue(a.matches("report").plans.isEmpty())
        assertEquals(0, a.matches("analysis").count)
        assertTrue(a.matches("repair").pullRequests.isEmpty())
        val b = search("b")
        val results = b.matches("report")
        for (doc in listOf(results.briefs.single(), results.plans.single())) {
            assertEquals("b", doc.ownerId)
            assertEquals("a", doc.hostId)
            assertEquals("Analysis", doc.card.thread)
        }
        assertEquals(pr, b.matches("repair").pullRequests.single())
    }

    @Test
    fun returningComputerRejectsAnAllComputersIndexEvenWithoutDocuments() {
        val rows = listOf(row("a", "Result A"), row("b", "Result B"))
        fun index(owner: String?) =
            DashboardSearch(rows, emptyList(), emptyList(), ownerFilter = owner)
        val selected = index("b")
        assertTrue(selected.matchesScope("b", emptyMap()))
        assertEquals("b", selected.matches("result").threads.single().hostId)
        assertFalse(selected.matchesScope(null, emptyMap()))
        val fallback = index(null)
        assertEquals(2, fallback.matches("result").threads.size)
        assertFalse(fallback.matchesScope("b", emptyMap()))
    }

    @Test
    fun aLateSummaryHitKeepsOriginalTextDespiteNormalizationAndMissingThreads() {
        val summary = "ﬃ ".repeat(110) + "Ｓhárd mismatch"
        val brief = BriefSummary("one", "Report", summary = summary, threadTitle = "Archived owner")
        val index =
            DashboardSearch(
                emptyList(),
                emptyList(),
                emptyList(),
                documents = mapOf("mac" to HostDocsState(briefs = listOf(brief))),
            )
        val hit = index.matches(" SHARD ").briefs.single()
        assertTrue(hit.snippet!!.endsWith("Ｓhárd mismatch"))
        assertTrue(checkNotNull(hit.snippet).length < 40)
        assertEquals(hit.card, index.matches("archived").briefs.single().card)
    }

    @Test
    fun documentKindsHaveIndependentLimitsAndNewestResultsWin() {
        val docs =
            HostDocsState(
                plans =
                    List(27) {
                        PlanSummary(
                            "$it",
                            "Migration",
                            at = "2026-01-${(it + 1).toString().padStart(2, '0')}T10:00:00Z",
                        )
                    },
                briefs = List(27) { BriefSummary("$it", "Migration") },
            )
        val index =
            DashboardSearch(emptyList(), emptyList(), emptyList(), documents = mapOf("a" to docs))
        val matches = index.matches("migration")
        assertEquals(50, matches.count)
        assertEquals(25, matches.briefs.size)
        assertEquals("26", matches.plans.first().card.id)
    }
}
