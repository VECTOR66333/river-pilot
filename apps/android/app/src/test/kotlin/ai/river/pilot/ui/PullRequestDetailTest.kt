package ai.river.pilot.ui

import ai.river.pilot.kit.CheckLog
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.MergeOutcome
import ai.river.pilot.kit.PullRequestCheck
import ai.river.pilot.kit.githubPullRequest
import ai.river.pilot.kit.mergeObstacle
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PullRequestDetailTest {
    private val url = "https://github.com/example/repo/pull/19"

    @Test
    fun onlyCanonicalMatchingGithubUrlsAreActionable() {
        assertTrue(githubPullRequest(url, 19))
        assertFalse(githubPullRequest(url, 20))
        for (bad in
            listOf(
                "$url/files",
                "$url#fragment",
                "$url?x",
                url.replace("https:", "http:"),
                url.replace("github.com", "github.com@other.invalid"),
                url.replace("repo", ".."),
                url.replace("repo", "repo%2Fother"),
                url.replace("19", "0"),
            )) {
            assertFalse(bad, githubPullRequest(bad))
        }
    }

    @Test
    fun mergeDistinguishesOutcomesAndNeverClaimsMissingOrMismatchedResults() {
        fun reply(outcome: String, target: String = url) = buildJsonObject {
            put("outcome", outcome)
            putJsonObject("pr") { put("url", target) }
        }
        assertEquals(MergeOutcome.Queued, MergeOutcome.decode(reply("queued"), url))
        assertEquals(MergeOutcome.Armed, MergeOutcome.decode(reply("armed"), url))
        assertEquals(MergeOutcome.Merged, MergeOutcome.decode(reply("merged"), url))
        assertNull(MergeOutcome.decode(reply("unknown"), url))
        assertNull(MergeOutcome.decode(reply("merged", "${url}9"), url))
        assertNull(MergeOutcome.decode(buildJsonObject {}, url))
    }

    @Test
    fun onlyRequiredFailuresBlockMergeWhilePendingChecksCanArm() {
        val pr =
            DashboardPR(
                "row",
                url,
                19,
                "thread",
                threadTitle = "Thread",
                title = "Title",
                state = "open",
                autoMerge = false,
            )
        val failed = PullRequestCheck("test", "failed", required = true)
        assertNotNull(pr.copy(checkDetails = listOf(failed)).mergeObstacle)
        assertNull(pr.copy(checkDetails = listOf(failed.copy(required = false))).mergeObstacle)
        assertNull(pr.copy(checkDetails = listOf(failed.copy(state = "pending"))).mergeObstacle)
        assertNotNull(pr.copy(isDraft = true).mergeObstacle)
        assertNotNull(pr.copy(state = "closed").mergeObstacle)
        assertNotNull(pr.copy(autoMerge = true).mergeObstacle)
        assertNotNull(pr.copy(mergeQueue = "queued").mergeObstacle)
    }

    @Test
    fun checkLogRejectsWrongCheckAndBoundsLongLinesAndTail() {
        val reply = buildJsonObject {
            put("check", "lint")
            put("log", "\u001b[31mError\u001b[0m\r\n\nend\r\n")
        }
        assertNull(CheckLog.decode(reply, "other"))
        assertEquals(listOf("Error", "", "end"), CheckLog.decode(reply, "lint")!!.lines)
        val log =
            CheckLog.decode(
                JsonPrimitive("before\n".repeat(30000) + "a".repeat(3000) + "\nlast"),
                "lint",
            )!!
        assertTrue(log.truncated)
        assertEquals(2000, log.lines.size)
        assertTrue(log.lines.all { it.length <= 2049 })
        assertEquals("last", log.lines.last())
    }
}
