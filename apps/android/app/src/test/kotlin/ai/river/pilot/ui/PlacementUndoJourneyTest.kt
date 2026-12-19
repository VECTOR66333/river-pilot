package ai.river.pilot.ui

import ai.river.pilot.isPlacementUndo
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.toJson
import android.app.Application
import android.view.KeyEvent
import android.view.View
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performSemanticsAction
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PlacementUndoJourneyTest : RiverPilotJourneyBase() {
    private val history
        get() = model.store.placementUndo

    private val actions
        get() = host.sends.map { it.getValue("args").jsonObject.getValue("action").jsonObject }

    private fun supported(extra: Int = 0) {
        connect(commands = true)
        val rows = checkNotNull(model.store.host(host.id)?.snapshot).threads
        val synthetic =
            List(extra) { rows.first { it.isRunning }.copy(id = "extra-$it", title = "Task $it") }
        val original = (rows + synthetic).associateBy { it.id }
        host.snapshotOverride = { owner, base ->
            val caps = base.getValue("capabilities").jsonObject
            JsonObject(
                base +
                    ("threads" to original.values.toList().toJson()) +
                    ("capabilities" to
                        JsonObject(caps + ("placementUndo" to JsonPrimitive(owner == host.id))))
            )
        }
        host.replyToCommand = { owner, args ->
            check(owner == host.id)
            val action = args.getValue("action").jsonObject
            val row = original.getValue(text(action, "id"))
            val place = action["placement"] ?: Placement.Active.toJson()
            val result = JsonObject(row.toJson().jsonObject + ("placement" to place))
            host.publishThread(row.id, result)
            result
        }
        compose.runOnIdle { model.store.resync(host.id) }
        settled { model.store.host(host.id)?.snapshot?.capabilities?.placementUndo == true }
    }

    private fun move(id: String, label: String) {
        val count = actions.size
        waitFor("thread-$id")
        compose.onNodeWithTag("thread-$id").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText(label).performClick()
        compose.onNodeWithTag("placement-confirm-accept").assertDoesNotExist()
        settled { actions.size == count + 1 && history.moves.value.none { it.pending } }
        assertEquals("place_with_undo", text(actions.last(), "action"))
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })
        waitFor("placement-bar")
    }

    private fun assertReservesSpace() {
        val bar = compose.onNodeWithTag("placement-bar").getBoundsInRoot()
        val dock = compose.onNodeWithTag("floating-navigation").getBoundsInRoot()
        val list = compose.onNodeWithTag("thread-list").getBoundsInRoot()
        assertTrue(list.bottom <= bar.top)
        assertTrue(bar.bottom > bar.top && bar.bottom < dock.top)
    }

    @Test
    fun movingFromARequestSourceExposesUndoInsteadOfReopeningReview() {
        supported()
        openInbox()
        compose.onNodeWithTag("inbox-q1").performScrollTo().performClick()
        compose.onNodeWithTag("needs-jump-${host.id}/${host.waitingThread}/q1").performClick()
        waitFor("thread-menu")
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithTag("chat-placement-Backlog").performScrollTo().performClick()
        waitFor("placement-bar")
        assertReservesSpace()
        compose.onNodeWithTag("needs-focus").assertDoesNotExist()
        settled { history.moves.value.singleOrNull()?.pending == false }
        assertEquals(host.waitingThread, text(actions.single(), "id"))
        compose.onNodeWithTag("placement-undo").performClick()
        waitFor("placement-bar", false)
        assertEquals("undo_placement", text(actions.last(), "action"))
        assertEquals(actions.first()["token"], actions.last()["token"])
    }

    @Test
    fun listOwnsBarAndMixedExpandedBatchUndoesNewestFirst() {
        supported()
        val active =
            checkNotNull(model.store.host(host.id)?.snapshot).threads.filter {
                it.placement == Placement.Active
            }
        val running = active.first { it.isRunning }
        val waiting = active.first { !it.isRunning }
        move(running.id, "Move to Backlog")
        compose.onNodeWithText("Moved to Backlog").assertIsDisplayed()
        assertReservesSpace()
        move(waiting.id, "Retire")
        compose.onNodeWithText("1 retired · 1 backlogged").assertIsDisplayed()
        compose.onNodeWithText("Latest: ${waiting.title} · Retired").assertIsDisplayed()
        compose.onNodeWithTag("placement-summary").performClick()
        compose.onNodeWithTag("placement-moves").assertIsDisplayed()
        assertReservesSpace()
        compose.onNodeWithText("Undo all").performClick()
        waitFor("placement-bar", false)
        assertEquals(
            listOf("undo_placement", "undo_placement"),
            actions.drop(2).map { text(it, "action") },
        )
        assertEquals(
            actions.take(2).reversed().map { it["token"] },
            actions.drop(2).map { it["token"] },
        )
    }

    @Test
    fun hiddenInConversationAndDismissedHistoryReopensForAnIndividualUndo() {
        supported()
        val active =
            checkNotNull(model.store.host(host.id)?.snapshot).threads.filter {
                it.placement == Placement.Active
            }
        val running = active.first { it.isRunning }
        val waiting = active.first { !it.isRunning }
        move(running.id, "Move to Backlog")
        val first = history.moves.value.single().token
        open(waiting.id)
        compose.onNodeWithTag("placement-bar").assertDoesNotExist()
        compose.runOnIdle { model.back() }
        waitFor("placement-bar")
        compose.onNodeWithContentDescription("Dismiss undo").performClick()
        waitFor("placement-bar", false)
        move(waiting.id, "Retire")
        compose.onNodeWithText("Retired").assertIsDisplayed()
        compose.onNodeWithContentDescription("Dismiss undo").performClick()
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithText("Undo move of “${waiting.title}”").assertIsDisplayed()
        compose.onNodeWithText("Review thread moves").performClick()
        compose.onNodeWithTag("undo-$first").performClick()
        settled { history.moves.value.size == 1 }
        assertEquals(first, text(actions.last(), "token"))
        compose.onNodeWithTag("placement-summary").performClick()
        compose.onNodeWithTag("placement-undo").performClick()
        waitFor("placement-bar", false)
        assertEquals(waiting.id, text(actions.last(), "id"))
    }

    @Test
    fun unconfirmedKeyboardUndoAfterDismissalReopensWithAnInlineRetry() {
        supported()
        val thread =
            checkNotNull(model.store.host(host.id)?.snapshot).threads.first { it.isRunning }
        move(thread.id, "Move to Backlog")
        compose.onNodeWithContentDescription("Dismiss undo").performClick()
        waitFor("placement-bar", false)
        val normalReply = host.replyToCommand
        compose.runOnIdle {
            host.replyToCommand = { _, _ -> JsonObject(emptyMap()) }
            assertTrue(history.undoLatest())
        }
        settled { history.moves.value.singleOrNull()?.retryUndo == true }
        compose.onNodeWithText("Undo unconfirmed").assertIsDisplayed()
        compose.runOnIdle { host.replyToCommand = normalReply }
        compose.onNodeWithText("Retry undo").performClick()
        waitFor("placement-bar", false)
        assertEquals(actions[1], actions[2])
    }

    @Test
    fun largerBatchScrollsIndependentlyAndLeavesTheDockClear() {
        val count = 26
        supported(extra = count)
        compose.runOnIdle {
            repeat(count) {
                history.place(
                    ThreadKey(host.id, "extra-$it"),
                    Placement.Active,
                    Placement.Backlog,
                ) {
                    false
                }
            }
        }
        settled { history.moves.value.size == count && history.moves.value.none { it.pending } }
        compose.onNodeWithTag("placement-summary").performClick()
        val last = history.moves.value.last()
        compose.onNodeWithTag("placement-moves").performScrollToIndex(count - 1)
        compose.onNodeWithTag("undo-${last.token}").assertIsDisplayed()
        compose.onNodeWithText("Undo all").assertIsDisplayed()
        assertReservesSpace()
        compose.onNodeWithContentDescription("Dismiss undo").performClick()
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithText("Undo move of “Task 25”").performClick()
        settled { history.moves.value.size == count - 1 }
        assertEquals("extra-25", text(actions.last(), "id"))
    }

    @Test
    fun hardwareUndoDoesNotFallThroughFromAnEmptyFocusedComposeEditor() {
        lateinit var view: View
        compose.setContent {
            view = LocalView.current
            BasicTextField(
                value = "",
                onValueChange = {},
                modifier = Modifier.testTag("empty-editor"),
            )
        }
        fun key(modifiers: Int) =
            KeyEvent(0, 0, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_Z, 0, modifiers)
        val ctrl = key(KeyEvent.META_CTRL_ON)
        val cmd = key(KeyEvent.META_META_ON)
        assertTrue(ctrl.isPlacementUndo(null, false))
        assertTrue(cmd.isPlacementUndo(null, false))
        assertFalse(ctrl.isPlacementUndo(null, true))
        assertFalse(
            key(KeyEvent.META_CTRL_ON or KeyEvent.META_SHIFT_ON).isPlacementUndo(null, false)
        )
        compose.onNodeWithTag("empty-editor").performClick()
        compose.runOnIdle {
            assertFalse(ctrl.isPlacementUndo(view.rootView.findFocus(), false))
            assertFalse(cmd.isPlacementUndo(view.rootView.findFocus(), false))
        }
    }
}
