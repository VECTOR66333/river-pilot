package ai.river.pilot.ui

import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.MobileDashboard
import ai.river.pilot.kit.Need
import ai.river.pilot.kit.NeedPR
import ai.river.pilot.kit.NeedsList
import ai.river.pilot.kit.PullRequestCheck
import ai.river.pilot.kit.RiverPilotJson
import ai.river.pilot.kit.ThreadKey
import android.app.Application
import android.content.ClipboardManager
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeUp
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CompletableDeferred
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class NeedsParityJourneyTest : RiverPilotJourneyBase() {
    private val url = "https://github.com/example/mobile/pull/19"
    private val merges = CopyOnWriteArrayList<Pair<String, JsonObject>>()
    private val release = CompletableDeferred<Unit>()
    private val log = "first\n" + "a".repeat(3000) + "\n" + "body\n".repeat(2100) + "last"
    @Volatile private lateinit var pr: DashboardPR
    private lateinit var need: Need

    private fun review(
        mergeSupported: Boolean = true,
        failed: Boolean = false,
        linked: Boolean = false,
    ) {
        connect()
        val reporter = if (linked) host.secondHost else host.id
        pr =
            DashboardPR(
                id = "row",
                url = url,
                number = 19,
                threadId = host.waitingThread,
                threadTitle = host.waitingTitle,
                threadHost = if (linked) host.id else null,
                title = "Live dashboard title",
                state = "OPEN",
                checks = if (failed) "failed" else "passed",
                reviewDecision = "APPROVED",
                autoMerge = false,
                lastCheckedAt = Instant.now().toString(),
                checkDetails =
                    if (failed) listOf(PullRequestCheck("test", "failed", required = true))
                    else emptyList(),
            )
        need =
            Need(
                id = "pr",
                kind = "pr_approval",
                title = "Review the change",
                url = url,
                threadId = host.waitingThread,
                version = "v1",
                pr = NeedPR(url = url, number = 19, title = "Earlier title", readyToMerge = true),
            )
        host.needs = listOf(need)
        host.snapshotOverride = { _, snapshot ->
            val capabilities =
                snapshot.getValue("capabilities").jsonObject +
                    ("mergePr" to JsonPrimitive(mergeSupported))
            JsonObject(snapshot + ("capabilities" to JsonObject(capabilities)))
        }
        host.replyToCall = { computer, call, args ->
            when (call) {
                "needs" ->
                    if (computer == host.id) null
                    else RiverPilotJson.encodeToJsonElement(NeedsList(emptyList(), 0))
                "dashboard" -> {
                    val listed = if (computer == reporter) listOf(pr) else emptyList()
                    RiverPilotJson.encodeToJsonElement(
                        MobileDashboard(
                            listed,
                            emptyList(),
                            totalPRs = listed.size,
                            moreHistory = false,
                            truncated = false,
                        )
                    )
                }
                "merge_pr" -> {
                    merges.add(computer to args)
                    release.await()
                    buildJsonObject { put("outcome", "queued") }
                }
                "pr_check_log" ->
                    buildJsonObject {
                        put("check", "test")
                        put("log", log)
                    }
                else -> null
            }
        }
        if (linked) host.publishMacs(includeSecond = true)
        compose.runOnIdle { model.store.resync(host.id) }
        settled {
            model.store.needs.value[host.id]?.needs == listOf(need) &&
                model.dashboard.pullRequests(model.store).singleOrNull()?.pr == pr &&
                model.dashboard.currentGenerations.value[reporter] ==
                    model.store.host(reporter)?.syncGeneration
        }
        openInbox()
        compose.onNodeWithTag("needs-filter-pullRequests").performScrollTo().performClick()
        compose.onNodeWithTag("need-pr").performClick()
    }

    @Test
    fun liveEvidenceAndSharedConfirmationSendOnlyTheChosenMethodOnce() {
        review()
        compose.onNodeWithText("example/mobile #19").assertIsDisplayed()
        compose.onNodeWithText(pr.title).assertIsDisplayed()
        compose.onNodeWithText("Checks passed").assertIsDisplayed()
        compose.onNodeWithText("Approved").assertIsDisplayed()
        val merge = compose.onNodeWithTag("merge-need-pr")
        merge.performClick()
        compose.onNodeWithText("Cancel").performClick()
        merge.performClick()
        compose.onNodeWithTag("pr-method-rebase").performClick()
        assertTrue(merges.isEmpty())
        try {
            compose.onNodeWithTag("pr-merge-confirm").performClick()
            settled { merges.isNotEmpty() }
            merge.assertIsNotEnabled()
        } finally {
            release.complete(Unit)
        }
        waitFor("pr-merge-result")
        assertEquals(
            host.id to
                buildJsonObject {
                    put("threadId", host.waitingThread)
                    put("url", url)
                    put("method", "rebase")
                },
            merges.single(),
        )
        assertNull(host.acted("dismiss_need"))
    }

    @Test
    fun changingTheNeedOrItsChecksInvalidatesConfirmationAndDismissStaysSeparate() {
        review()
        val merge = compose.onNodeWithTag("merge-need-pr")
        merge.performClick()
        compose.onNodeWithTag("pr-merge-confirm").assertIsDisplayed()
        host.publishNeeds(listOf(need.copy(version = "v2")))
        waitFor("pr-merge-confirm", present = false)
        waitFor("merge-need-pr")
        merge.performClick()
        pr = pr.copy(checks = "failed", title = "Updated title")
        host.changePullRequestTitle(pr.title)
        settled { model.dashboard.pullRequests(model.store).singleOrNull()?.pr == pr }
        compose.onNodeWithTag("pr-merge-confirm").assertDoesNotExist()
        compose.onNodeWithText("Checks failed").assertIsDisplayed()
        merge.assertDoesNotExist()
        compose.onNodeWithTag("dismiss-need-pr").performClick()
        assertEquals("v2", text(acted("dismiss_need"), "version"))
        assertTrue(merges.isEmpty())
    }

    @Test
    fun ownerDashboardFailureRevokesLinkedConfirmationUntilAnIdenticalRefreshSucceeds() {
        review(linked = true)
        compose.onNodeWithTag("merge-need-pr").performClick()
        compose.onNodeWithTag("pr-merge-confirm").assertIsDisplayed()
        val reply = checkNotNull(host.replyToCall)
        host.replyToCall = { computer, call, args ->
            if (computer == host.id && call == "dashboard") JsonPrimitive("invalid dashboard")
            else reply(computer, call, args)
        }
        host.changePullRequestTitle(pr.title)
        settled { host.id in model.dashboard.errors.value }
        waitFor("pr-merge-confirm", present = false)
        compose.onNodeWithText("Status unavailable").assertIsDisplayed()
        compose.onNodeWithText("Checks passed").assertDoesNotExist()
        compose.onNodeWithTag("merge-need-pr").assertDoesNotExist()

        host.replyToCall = reply
        host.changePullRequestTitle(pr.title)
        waitFor("merge-need-pr")
        compose.onNodeWithTag("pr-merge-confirm").assertDoesNotExist()
        assertTrue(merges.isEmpty())
    }

    @Test
    fun changingOwnersOnALinkedDashboardRevokesConfirmationWithoutRetargeting() {
        review(linked = true)
        val original = model.dashboard.pullRequests(model.store).single()
        assertEquals(host.secondHost, original.hostId)
        assertEquals(host.id, original.threadKey.host)
        compose.onNodeWithTag("merge-need-pr").performClick()
        compose.onNodeWithTag("pr-merge-confirm").assertIsDisplayed()
        pr = pr.copy(threadHost = host.secondHost)
        host.changePullRequestTitle(pr.title)
        settled { model.dashboard.pullRequests(model.store).singleOrNull()?.pr == pr }
        compose.onNodeWithTag("pr-merge-confirm").assertDoesNotExist()
        compose.onNodeWithTag("merge-need-pr").assertDoesNotExist()
        compose.onNodeWithText("Checks passed").assertDoesNotExist()
        compose.onNodeWithTag("dismiss-need-pr").assertIsEnabled()
        assertTrue(merges.isEmpty())
        assertNull(host.acted("dismiss_need"))
    }

    @Test
    fun expiredObservationRevokesConfirmationEvenWithPassingChecks() {
        review(linked = true)
        compose.onNodeWithTag("merge-need-pr").performClick()
        compose.onNodeWithTag("pr-merge-confirm").assertIsDisplayed()
        pr = pr.copy(lastCheckedAt = Instant.now().minusSeconds(601).toString())
        host.changePullRequestTitle(pr.title)
        settled { model.dashboard.pullRequests(model.store).singleOrNull()?.pr == pr }
        compose.onNodeWithTag("pr-merge-confirm").assertDoesNotExist()
        compose.onNodeWithTag("merge-need-pr").assertDoesNotExist()
        compose.onNodeWithText("Checks passed").assertDoesNotExist()
        for (timestamp in listOf(null, "not-a-timestamp")) {
            pr = pr.copy(lastCheckedAt = timestamp)
            host.changePullRequestTitle(pr.title)
            settled { model.dashboard.pullRequests(model.store).singleOrNull()?.pr == pr }
            compose.onNodeWithTag("merge-need-pr").assertDoesNotExist()
            compose.onNodeWithText("Checks passed").assertDoesNotExist()
            compose.onNodeWithTag("open-need-pr").assertIsEnabled().performClick()
            compose.onNodeWithTag("pr-merge").assertIsNotEnabled()
            compose.onNodeWithTag("pr-detail-done").performClick()
        }
        assertTrue(merges.isEmpty())
    }

    @Test
    fun reopeningADirectDashboardAfterLosingItsTimestampDoesNotRestoreMerge() {
        review()
        for (timestamp in listOf(Instant.now().minusSeconds(601).toString(), null)) {
            pr = pr.copy(lastCheckedAt = timestamp)
            host.changePullRequestTitle(pr.title)
            settled { model.dashboard.pullRequests(model.store).singleOrNull()?.pr == pr }
            compose.onNodeWithTag("open-need-pr").performClick()
            compose.onNodeWithTag("pr-merge").assertIsNotEnabled()
            compose.onNodeWithTag("pr-copy-link").assertIsEnabled()
            compose.onNodeWithTag("pr-detail-done").performClick()
        }
        assertTrue(merges.isEmpty())
    }

    @Test
    fun readOnlyHostShowsChecksButNeverOffersMerge() {
        review(mergeSupported = false)
        compose.onNodeWithText("Checks passed").assertIsDisplayed()
        compose.onNodeWithTag("merge-need-pr").assertDoesNotExist()
        compose.onNodeWithTag("open-need-pr").assertIsEnabled()
        host.publishOffline()
        waitFor("needs-offline")
        compose.onNodeWithText("Checks passed").assertDoesNotExist()
        compose.onNodeWithTag("dismiss-need-pr").assertIsNotEnabled()
    }

    @Test
    fun detailCopiesCanonicalLinkAndWholeLogBeyondLineAndViewportLimits() {
        review(failed = true)
        val clipboard =
            RuntimeEnvironment.getApplication().getSystemService(ClipboardManager::class.java)
        compose.onNodeWithTag("open-need-pr").performClick()
        compose.onNodeWithTag("pr-copy-link").performScrollTo().performClick()
        assertEquals(url, clipboard.primaryClip!!.getItemAt(0).text.toString())
        compose.onNodeWithTag("pr-check-0").performScrollTo().performClick()
        waitFor("pr-copy-log")
        compose.onNodeWithText("Showing a shortened log.").assertIsDisplayed()
        compose.onNodeWithTag("pr-copy-log").performClick()
        assertEquals(log, clipboard.primaryClip!!.getItemAt(0).text.toString())
        assertTrue(merges.isEmpty())
    }

    @Test
    fun peekRendersTableCellsAndFencedCodeWithoutOpeningTheConversation() {
        connect()
        val key = ThreadKey(host.id, host.waitingThread)
        openInbox()
        compose.onNodeWithTag("needs-filter-questions").performClick()
        compose.onNodeWithTag("needs-peek").performClick()
        settled { model.store.transcript(key).loaded }
        host.publishItem(
            key.thread,
            "tail",
            "assistant",
            "| Step | Status |\n| --- | --- |\n| Build | **Passed** |\n\n```sh\nmake test\n```",
            250,
        )
        settled { model.store.transcript(key).items.any { it.id == "tail" } }
        // Expand Peek from its compact detent to read the entire table and code block.
        val peek = compose.onNodeWithTag("thread-peek")
        val medium = peek.fetchSemanticsNode().boundsInRoot.height
        peek.performTouchInput { swipeUp(startY = 24f, endY = -height.toFloat()) }
        assertTrue(peek.fetchSemanticsNode().boundsInRoot.height > medium)
        fun bounds(cell: String) =
            compose.onNodeWithText(cell).assertIsDisplayed().getBoundsInRoot()
        val step = bounds("Step")
        val status = bounds("Status")
        val build = bounds("Build")
        val passed = bounds("Passed")
        assertTrue(step.right < status.left && step.bottom < build.top)
        assertEquals(step.left, build.left)
        assertEquals(status.left, passed.left)
        assertEquals(build.top, passed.top)
        assertTrue(bounds("make test").top > passed.bottom)
        compose.onNodeWithTag("peek-close").performClick()
        assertNull(model.route)
        assertTrue(host.readChanges.isEmpty() && host.answers.isEmpty())
    }
}
