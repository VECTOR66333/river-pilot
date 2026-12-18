package ai.river.pilot.ui

import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemState
import android.app.Application
import android.net.ConnectivityManager
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class ChatRequestJourneyTest : RiverPilotJourneyBase() {
    private val field
        get() = compose.onNodeWithTag("composer")

    private val send
        get() = compose.onNodeWithTag("send")

    private val toggle
        get() = compose.onNodeWithTag("request-toggle-q1")

    @Test
    fun minimizeKeepsTheAnswerSeparateFromTheMessageAndRestoresItOffline() {
        connect()
        val key = open(host.waitingThread)
        field.performTextInput("Use roots")
        field.assertTextContains("Use roots")
        accessibleTarget(toggle)
        toggle.performClick()
        compose.onNodeWithTag("docked-question").assertDoesNotExist()
        val bounds = toggle.getBoundsInRoot()
        assertTrue((bounds.bottom - bounds.top).value in 48f..49f)
        field.performTextInput("Check both clients")
        field.assertTextContains("Check both clients")
        assertTrue(model.drafts.hasDraft(key))
        toggle.performClick()
        field.assertTextContains("Use roots")
        host.publishOffline()
        settled { model.store.host(key.host)?.online != true }
        send.assertIsNotEnabled()
        toggle.performClick()
        field.assertTextContains("Check both clients")
        assertTrue(host.answers.isEmpty() && host.sends.isEmpty())
    }

    @Test
    fun steppingBetweenRequestsKeepsPendingApprovalLockedAndAnswerIntact() {
        connect()
        val key = open(host.waitingThread)
        field.performTextInput("Use the roots")
        host.publishApproval(key.thread)
        waitFor("request-toggle-q1")
        val next = compose.onNodeWithContentDescription("Next request")
        val previous = compose.onNodeWithContentDescription("Previous request")
        next.performClick()
        field.performTextInput("Keep this draft")
        compose.onNodeWithTag("approve").performClick()
        settled { host.approvals.isNotEmpty() }
        previous.performClick()
        field.assertTextContains("Use the roots")
        next.performClick()
        field.assertTextContains("Keep this draft")
        compose.onNodeWithTag("approve").assertIsNotEnabled()
        previous.performClick()
        send.performClick()
        settled { host.answers.isNotEmpty() }
        assertEquals(1, host.approvals.size)
        assertTrue(host.sends.isEmpty())
    }

    @Test
    fun dockedApprovalAllowsOnlyAfterTheMatchingFullBodyArrives() {
        val network =
            RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager::class.java)
        shadowOf(network)
            .setRestrictBackgroundStatus(ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED)
        connect()
        val full = host.approvalText
        host.turns = true
        host.cutRequest("ap1", full.take(12), full.toByteArray().size.toLong())
        compose.runOnIdle { model.store.resync(host.id) }
        settled { model.store.host(host.id)?.turns == true }
        val key = open(host.approvalThread)
        settled { host.bodyReads.isNotEmpty() }
        val allow = compose.onNodeWithTag("approve")
        allow.assertIsNotEnabled()
        host.finishBody(full, next = null, bytes = full.toByteArray().size)
        settled { model.store.transcript(key).items.any { it.id == "ap1" && it.text == full } }
        compose.onNodeWithText(full).assertIsDisplayed()
        allow.assertIsEnabled()
        assertTrue(host.approvals.isEmpty())
    }

    @Test
    fun failedAnswerSurvivesMinimizeAndRetriesOnlyToItsRequest() {
        connect()
        val key = open(host.waitingThread)
        host.rejectAnswer = true
        field.performTextInput("Keep both pins")
        send.performClick()
        settled { model.drafts.drafts.value.values.singleOrNull()?.error != null }
        toggle.performClick()
        field.performTextInput("Review before rollout")
        toggle.performClick()
        field.assertTextContains("Keep both pins")
        host.rejectAnswer = false
        send.performClick()
        settled { host.answers.size == 2 }
        assertEquals(host.answers.first()["args"], host.answers.last()["args"])
        send.assertIsNotEnabled()
        toggle.performClick()
        field.assertTextContains("Review before rollout")
        assertTrue(model.drafts.hasDraft(key))
        assertTrue(host.sends.isEmpty())
    }

    @Test
    fun longPressQueuesButATapStillSteers() {
        connect()
        open(host.runningThread)
        field.performTextInput("After the review")
        send.performTouchInput { longClick() }
        assertTrue(host.sends.isEmpty())
        compose.onNodeWithTag("send-after-turn").performClick()
        settled { host.sends.size == 1 }
        field.performTextInput("Join now")
        send.performClick()
        settled { host.sends.size == 2 }
        assertEquals(
            listOf("queue_after_turn", "steer"),
            host.sends.map {
                text(it.getValue("args").jsonObject.getValue("action").jsonObject, "delivery")
            },
        )
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun growingTheSameReplyFollowsOnlyWhileReadingTheBottom() {
        connect()
        val key = open(host.runningThread)
        for (seq in 20..56) host.publishItem(
            key.thread,
            "earlier-$seq",
            "assistant",
            "Entry $seq",
            seq,
        )
        fun stream(lines: Int) {
            val content = (1..lines).joinToString("\n\n") { "Paragraph $it" }
            host.publishToolHeader(
                Item(
                    id = "tail",
                    display = "reply",
                    threadId = key.thread,
                    kind = ItemKind.Assistant,
                    seq = 57,
                    state = ItemState.Running,
                    text = content,
                )
            )
            settled { model.store.transcript(key).items.lastOrNull()?.text == content }
            compose.waitForIdle()
        }
        stream(3)
        stream(45)
        val jump = compose.onNodeWithTag("jump-to-latest")
        jump.assertDoesNotExist()
        val list = compose.onNode(hasScrollToIndexAction())
        val last = compose.onNodeWithTag("assistant-tail")
        val bottom = last.getBoundsInRoot().bottom
        list.performTouchInput { swipeDown() }
        jump.assertIsDisplayed()
        val anchor = model.store.transcript(key).scrollAnchor
        stream(80)
        assertEquals(anchor, model.store.transcript(key).scrollAnchor)
        jump.performClick()
        stream(95)
        jump.assertDoesNotExist()
        assertEquals(bottom.value, last.getBoundsInRoot().bottom.value, 1f)
    }
}
