package ai.river.pilot.ui

import ai.river.pilot.kit.ThreadStatus
import android.app.Application
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class QueueAfterTurnJourneyTest : RiverPilotJourneyBase() {
    private val send
        get() = compose.onNodeWithTag("send")

    private val noMenu = SemanticsMatcher.keyNotDefined(SemanticsActions.OnLongClick)

    @Test
    fun holdingSendOffersAChoiceAndOnlySelectingAfterTurnEnqueuesTheDraft() {
        connect(commands = true)
        val key = open(host.runningThread)
        send.assert(noMenu)
        compose.onNodeWithTag("composer").performTextInput("Next task")
        val request = compose.runOnIdle { model.messageDraft(key).requestId }
        send.performTouchInput { longClick() }
        waitFor("send-after-turn")
        assertTrue(host.sends.isEmpty())
        compose.onNodeWithTag("send-after-turn").performClick()
        settled { host.sends.isNotEmpty() && model.messageDraft(key).text.isEmpty() }
        val args = host.sends.single().getValue("args").jsonObject
        val action = args.getValue("action").jsonObject
        assertEquals("queue_after_turn", text(action, "delivery"))
        assertEquals(request, text(action, "request"))
        assertEquals("Next task", text(action, "prompt"))
        assertTrue(args.containsKey("command"))
    }

    @Test
    fun menuClosesWhenTurnEndsAndIsAbsentAfterCapabilityLossButTapStillSteers() {
        connect()
        val key = open(host.runningThread)
        compose.onNodeWithTag("composer").performTextInput("Live update")
        send.performTouchInput { longClick() }
        waitFor("send-steer-now")
        host.publishStatus(key.thread, ThreadStatus.Idle)
        waitFor("send-steer-now", present = false)
        send.assert(noMenu)
        host.snapshotOverride = { _, snapshot ->
            val capabilities = snapshot.getValue("capabilities").jsonObject - "queueAfterTurn"
            JsonObject(snapshot + ("capabilities" to JsonObject(capabilities)))
        }
        resynced(key)
        host.publishStatus(key.thread, ThreadStatus.Running)
        waitFor("stop")
        send.assert(noMenu).performClick()
        assertEquals("steer", text(acted("send"), "delivery"))
        assertEquals(1, host.sends.size)
    }
}
