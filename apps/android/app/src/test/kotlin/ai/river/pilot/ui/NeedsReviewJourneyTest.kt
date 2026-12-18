package ai.river.pilot.ui

import ai.river.pilot.kit.Need
import ai.river.pilot.kit.ThreadKey
import android.app.Application
import android.net.ConnectivityManager
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class NeedsReviewJourneyTest : RiverPilotJourneyBase() {
    @Test
    fun movesBetweenPendingRequestsAndRetainsDraftUntilHostResolution() {
        connect()
        openInbox()
        val approval = compose.onNodeWithTag("inbox-ap1")
        accessibleTarget(approval)
        approval.performClick()
        compose.onNodeWithTag("needs-previous").assertIsNotEnabled()
        val next = compose.onNodeWithTag("needs-next")
        accessibleTarget(next)
        next.performClick()
        next.assertIsNotEnabled()
        val question = model.store.host(host.id)!!.snapshot!!.items.single { it.id == "q1" }
        val input =
            compose.onNodeWithTag("answer-text-${question.request!!.questions!!.single().id}")
        input.performScrollTo().performTextInput("Draft")
        compose.onNodeWithTag("needs-previous").performClick()
        compose.onNodeWithTag("approve").performClick()
        settled { host.approvals.isNotEmpty() }
        compose.onNodeWithTag("approve").assertIsNotEnabled()
        input.assertDoesNotExist()
        host.resolveRequest("ap1")
        host.finishApproval()
        waitFor("answer")
        input.assertTextContains("Draft")
        compose.onNodeWithTag("needs-previous").assertIsNotEnabled()
        next.assertIsNotEnabled()
        assertTrue(host.answers.isEmpty())
        host.resolveRequest("q1")
        waitFor("inbox-empty")
        compose.onNodeWithTag("needs-focus").assertDoesNotExist()
    }

    @Test
    fun filtersBeforeSteppingAndDoesNotAdvanceOutsideTheChosenCategory() {
        connect()
        val pr =
            Need(id = "pr", kind = "pr_pending", title = "Review", threadId = host.waitingThread)
        val decision =
            Need(
                id = "d",
                kind = "decision",
                title = "Decision",
                questionId = "q1",
                threadId = host.waitingThread,
            )
        host.publishNeeds(listOf(pr, decision))
        settled { model.store.needs.value[host.id]?.needs?.size == 2 }
        openInbox()
        compose.onNodeWithTag("needs-filter-all").assertIsSelected().assertTextContains("All 3")
        val chip = compose.onNodeWithTag("needs-filter-questions")
        accessibleTarget(chip)
        chip.assertTextContains("Questions 1").performClick()
        compose.onNodeWithTag("inbox-ap1").assertDoesNotExist()
        compose.onNodeWithTag("inbox-q1").performClick()
        compose.onNodeWithTag("needs-next").assertIsNotEnabled()
        host.publishNeeds(listOf(pr))
        settled { model.store.needs.value[host.id]?.needs?.size == 1 }
        host.resolveRequest("q1")
        waitFor("needs-filter-questions")
        chip.assertIsSelected()
        compose.onNodeWithTag("inbox-empty").assertDoesNotExist()
        compose.onNodeWithTag("needs-filter-pullRequests").performScrollTo().performClick()
        compose.onNodeWithTag("need-pr").assertIsDisplayed()
    }

    @Test
    fun peekReadsOnlyTheRequestedThreadAndDoesNotAcknowledgeOrAnswerIt() {
        connect()
        val key = ThreadKey(host.id, host.waitingThread)
        openInbox()
        compose.onNodeWithTag("needs-filter-questions").performClick()
        val peek = compose.onNodeWithTag("needs-peek")
        accessibleTarget(peek)
        val actions = host.actions.size
        peek.performClick()
        waitFor("thread-peek")
        settled { model.store.transcript(key).loaded }
        host.publishItem(key.thread, "tail", "assistant", "New context", 250)
        settled { model.store.transcript(key).items.any { it.id == "tail" } }
        compose.onNodeWithText("New context").assertIsDisplayed()
        val inSheet = hasAnyAncestor(hasTestTag("thread-peek"))
        for (tag in listOf("approve", "answer", "dismiss", "composer")) compose
            .onNode(hasTestTag(tag) and inSheet)
            .assertDoesNotExist()
        compose.onNodeWithTag("peek-close").performClick()
        waitFor("thread-peek", present = false)
        assertNull(model.route)
        assertEquals(actions, host.actions.size)
        assertTrue(host.approvals.isEmpty() && host.answers.isEmpty() && host.sends.isEmpty())
        peek.performClick()
        waitFor("peek-open-thread")
        compose.onNodeWithTag("peek-open-thread").performClick()
        settled { model.route == key }
    }

    @Test
    fun retryAfterFailedApprovalPageWaitsForTheFullMatchingRequest() {
        // Data Saver prevents a background prefetch from winning the race to the first page.
        val network =
            RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager::class.java)
        shadowOf(network)
            .setRestrictBackgroundStatus(ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED)
        connect()
        val key = ThreadKey(host.id, host.approvalThread)
        val full = host.approvalText
        host.turns = true
        host.cutRequest("ap1", full.take(12), full.toByteArray().size.toLong())
        compose.runOnIdle { model.store.resync(host.id) }
        settled { model.store.host(host.id)?.turns == true }
        host.holdTranscriptPages = true
        openInbox()
        compose.onNodeWithTag("inbox-ap1").performClick()
        settled { host.heldTranscriptPages.isNotEmpty() }
        host.failTranscriptPage()
        settled { model.store.transcript(key).error != null }
        val allow = compose.onNodeWithTag("approve")
        allow.assertIsNotEnabled()
        compose.onNodeWithTag("approval-load-ap1").performClick()
        settled { host.heldTranscriptPages.isNotEmpty() }
        allow.assertIsNotEnabled()
        host.releaseTranscriptPage()
        settled { model.store.transcript(key).loaded && host.bodyReads.isNotEmpty() }
        allow.assertIsNotEnabled()
        host.finishBody(full, next = null, bytes = full.toByteArray().size)
        waitFor("approval-wait-ap1", present = false)
        compose.onNodeWithText(full).assertIsDisplayed()
        allow.assertIsEnabled()
        assertTrue(host.approvals.isEmpty())
    }

    @Test
    fun returningAfterResolvingTheMiddleRequestRestoresTheListNotAnUnrelatedApproval() {
        connect()
        host.publishNeeds(
            listOf(
                Need(
                    id = "pr",
                    kind = "pr_pending",
                    title = "Review",
                    threadId = host.waitingThread,
                )
            )
        )
        settled { model.store.needs.value[host.id]?.needs?.size == 1 }
        openInbox()
        compose.onNodeWithTag("inbox-q1").performClick()
        compose.onNodeWithTag("needs-next").assertIsEnabled()
        compose.onNodeWithTag("needs-previous").assertIsEnabled()
        compose.onNodeWithTag("needs-jump-${host.id}/${host.waitingThread}/q1").performClick()
        waitFor("composer")
        host.resolveRequest("q1")
        settled {
            model.store.host(host.id)!!.snapshot!!.items.none {
                it.id == "q1" && it.isPendingRequest
            }
        }
        compose.onNodeWithTag("back").performClick()
        waitFor("inbox-ap1")
        compose.onNodeWithTag("needs-focus").assertDoesNotExist()
        compose.onNodeWithTag("inbox-ap1").performClick()
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithTag("inbox-ap1").assertIsDisplayed()
    }

    @Test
    fun offlineComputerCannotActOnCachedCards() {
        connect()
        openInbox()
        compose.onNodeWithTag("inbox-ap1").performClick()
        compose.onNodeWithTag("approve").assertIsEnabled()
        host.publishOffline()
        settled { model.store.host(host.id)?.online == false }
        compose.onNodeWithTag("needs-offline").assertIsDisplayed()
        compose.onNodeWithTag("approve").assertIsNotEnabled()
        compose.onNodeWithTag("deny").assertIsNotEnabled()
        assertTrue(host.approvals.isEmpty())
    }
}
