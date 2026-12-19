package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.MergeMethod
import ai.river.pilot.kit.MobileDashboard
import ai.river.pilot.kit.Need
import ai.river.pilot.kit.NeedPR
import ai.river.pilot.kit.NeedsList
import ai.river.pilot.kit.PullRequestCheck
import ai.river.pilot.kit.RiverPilotJson
import android.app.Application
import androidx.compose.foundation.layout.Column
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.text.TextLayoutResult
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PrReviewTest : RiverPilotJourneyBase() {
    private val url = "https://github.com/example/project/pull/42"
    private val merges = CopyOnWriteArrayList<JsonObject>()
    private val app
        get() = RuntimeEnvironment.getApplication()

    private fun dashboard(checks: List<PullRequestCheck> = emptyList(), linked: Boolean = false) {
        connect()
        val reporter = if (linked) host.secondHost else host.id
        val row =
            DashboardPR(
                id = "review",
                url = url,
                number = 42,
                threadId = host.waitingThread,
                threadHost = host.id,
                threadTitle = host.waitingTitle,
                title = "Update project",
                state = "open",
                autoMerge = false,
                reviewDecision = "APPROVED",
                checks = if (checks.isEmpty()) "passed" else "pending",
                checkDetails = checks,
                lastCheckedAt = Instant.now().minusSeconds(if (linked) 570 else 0).toString(),
            )
        val need =
            Need(
                id = "review",
                kind = "pr_approval",
                title = "Review",
                url = url,
                threadId = host.waitingThread,
                pr = NeedPR(url = url, number = 42, readyToMerge = true),
            )
        host.needs = listOf(need)
        host.snapshotOverride = { _, snapshot ->
            val caps =
                snapshot.getValue("capabilities").jsonObject + ("mergePr" to JsonPrimitive(true))
            JsonObject(snapshot + ("capabilities" to JsonObject(caps)))
        }
        host.replyToCall = { computer, call, args ->
            when (call) {
                "needs" ->
                    if (computer == host.id) null
                    else RiverPilotJson.encodeToJsonElement(NeedsList(emptyList(), 0))
                "dashboard" -> {
                    val prs = if (computer == reporter) listOf(row) else emptyList()
                    RiverPilotJson.encodeToJsonElement(
                        MobileDashboard(
                            prs,
                            emptyList(),
                            totalPRs = prs.size,
                            moreHistory = false,
                            truncated = false,
                        )
                    )
                }
                "merge_pr" -> {
                    merges.add(args)
                    JsonObject(emptyMap())
                }
                else -> null
            }
        }
        if (linked) host.publishMacs(includeSecond = true)
        compose.runOnIdle { model.store.resync(host.id) }
        settled {
            model.store.needs.value[host.id]?.needs == listOf(need) &&
                model.dashboard.pullRequests(model.store).singleOrNull()?.let {
                    it.pr == row && model.dashboard.target(it, model.store) != null
                } == true
        }
    }

    @Test
    fun failureAndPendingChecksPrecedeMergeWithNamesAndRequiredStatus() {
        dashboard(
            listOf(
                PullRequestCheck("Build", "passed", required = true),
                PullRequestCheck("Docs", "skipped"),
                PullRequestCheck("Unit", "pending", required = true),
                PullRequestCheck("Links", "failed", required = false),
            )
        )
        compose.onNodeWithTag("tab-PullRequests").performClick()
        compose.onNodeWithTag("pr-review").performClick()
        fun top(name: String, status: String) =
            compose
                .onNode(hasText(name) and hasText(status))
                .assertIsDisplayed()
                .getBoundsInRoot()
                .top
        val failed = top("Links", "Failed")
        val action =
            compose.onNodeWithText("View failed steps").assertIsEnabled().getBoundsInRoot().top
        val pending = top("Unit", "Pending · Required")
        val passed = top("Build", "Passed · Required")
        val skipped = top("Docs", "Skipped")
        val summary =
            compose
                .onNodeWithTag("pr-check-summary")
                .assertTextEquals("1 failed · 1 pending · 1 passed · 1 skipped")
                .getBoundsInRoot()
                .top
        val merge = compose.onNodeWithTag("pr-merge").assertIsEnabled().getBoundsInRoot().top
        assertTrue(
            listOf(failed, action, pending, passed, skipped, summary, merge).zipWithNext().all {
                (a, b) ->
                a < b
            }
        )
        assertTrue(merges.isEmpty())
    }

    @Test
    fun compactBadgesReflowWithoutTruncationAtLargeType() {
        dashboard()
        compose.onNodeWithTag("tab-PullRequests").performClick()
        val passed = compose.onNodeWithText("Checks passed", useUnmergedTree = true)
        val approved = compose.onNodeWithText("Approved", useUnmergedTree = true)
        assertEquals(passed.getBoundsInRoot().top, approved.getBoundsInRoot().top)
        compose.runOnIdle { fontScale.floatValue = 2f }
        assertTrue(approved.getBoundsInRoot().top >= passed.getBoundsInRoot().bottom)
        for (node in listOf(passed, approved)) {
            val layout = node.assertIsDisplayed().layout()
            // FlowRow can give the paragraph more width than the pill. Check the actual glyphs.
            assertEquals(1, layout.lineCount)
            assertEquals(layout.layoutInput.text.length, layout.getLineEnd(0))
            assertFalse(layout.isLineEllipsized(0))
            assertTrue(layout.getLineRight(0) <= layout.size.width)
            assertTrue(layout.getLineBottom(0) <= layout.size.height)
        }
    }

    @Test
    fun linkedChecksExpireWhileChoosingWithoutAnotherDashboardUpdate() {
        dashboard(linked = true)
        openInbox()
        compose.onNodeWithTag("needs-filter-pullRequests").performScrollTo().performClick()
        compose.onNodeWithTag("need-review").performClick()
        compose.onNodeWithTag("merge-need-review").assertIsEnabled()
        compose.onNodeWithTag("open-need-review").performClick()
        compose.onNodeWithTag("pr-merge").performClick()
        compose.runOnIdle { fontScale.floatValue = 2f }
        compose
            .onNodeWithText(app.getString(R.string.pr_merge_warning))
            .performScrollTo()
            .assertIsDisplayed()
        for ((method, description) in
            listOf(
                MergeMethod.Squash to R.string.pr_squash_history,
                MergeMethod.Rebase to R.string.pr_rebase_history,
                MergeMethod.Merge to R.string.pr_merge_history,
            )) {
            val choice = compose.onNodeWithTag("pr-method-${method.wire}")
            choice
                .assertTextContains(app.getString(description))
                .performScrollTo()
                .assertIsDisplayed()
                .performClick()
                .assertIsSelected()
            compose.onNodeWithTag("pr-merge-confirm").assertTextEquals(method.title)
        }
        compose.mainClock.advanceTimeBy(31_000)
        compose.onNodeWithTag("pr-merge-confirm").assertDoesNotExist()
        compose.onNodeWithTag("pr-merge").assertIsNotEnabled()
        compose.onNodeWithTag("pr-copy-link").assertIsEnabled()
        compose.onNodeWithTag("pr-detail-done").performClick()
        compose.onNodeWithTag("merge-need-review").assertDoesNotExist()
        compose.onNodeWithTag("open-need-review").assertIsEnabled()
        assertTrue(merges.isEmpty())
    }

    private fun SemanticsNodeInteraction.layout(): TextLayoutResult {
        val results = mutableListOf<TextLayoutResult>()
        performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(results) }
        return results.single()
    }

    @Test
    fun logSearchRevealsMatchesInsideWrappedLinesAtLargeTypeAndHidesIdleArrows() {
        val first = "x".repeat(1600) + "Failure"
        val second = "second failure"
        val lines = listOf(first) + List(60) { "output $it" } + second
        compose.setContent { RiverPilotTheme(readingPercent = 200) { Column { LogSearch(lines) } } }
        val previous =
            compose.onNodeWithContentDescription(app.getString(R.string.pr_previous_match))
        val next = compose.onNodeWithContentDescription(app.getString(R.string.pr_next_match))
        previous.assertDoesNotExist()
        next.assertDoesNotExist()
        val search = compose.onNodeWithTag("pr-log-search")
        search.performTextInput("failure")
        settled { compose.onAllNodesWithText("1 of 2").fetchSemanticsNodes().isNotEmpty() }
        val item = compose.onNodeWithText(first).assertIsSelected()
        val layout = item.layout()
        assertTrue(layout.lineCount > 1 && !layout.hasVisualOverflow)
        val highlight = layout.layoutInput.text.spanStyles.single()
        assertEquals(first.indexOf("Failure"), highlight.start)
        assertEquals(first.length, highlight.end)
        val match = layout.getBoundingBox(highlight.start)
        val y = item.fetchSemanticsNode().positionInRoot.y + match.center.y
        val viewport = compose.onNodeWithTag("pr-check-log").fetchSemanticsNode().boundsInRoot
        assertTrue(
            "Wrapped hit at $y should be inside $viewport",
            y in viewport.top..viewport.bottom,
        )
        next.assertIsDisplayed().performClick()
        compose.onNodeWithText(second).assertIsDisplayed().assertIsSelected()
        previous.performClick()
        item.assertIsSelected()
        search.performTextReplacement("missing")
        previous.assertDoesNotExist()
        next.assertDoesNotExist()
    }
}
