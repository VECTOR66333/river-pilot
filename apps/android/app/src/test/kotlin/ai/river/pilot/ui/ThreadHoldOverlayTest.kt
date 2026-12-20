package ai.river.pilot.ui

import ai.river.pilot.kit.Action
import ai.river.pilot.kit.Attention
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadRow
import ai.river.pilot.kit.ThreadStatus
import android.app.Application
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w400dp-h800dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ThreadHoldOverlayTest {
    @get:Rule val compose = createComposeRule()

    @Test
    fun menuStaysDirectlyBelowHeldRowWhenThereIsRoom() {
        val layout =
            calculateHoldOverlayLayout(
                previewTopPx = 120f,
                previewHeightPx = 44f,
                menuHeightPx = 200f,
                viewportHeightPx = 800f,
                safeTopPx = 24f,
                safeBottomPx = 24f,
                edgePaddingPx = 14f,
                previewMenuGapPx = 10f,
                previewLiftPx = 4f,
            )

        assertEquals(-4f, layout.previewOffsetPx)
        assertEquals(170f, layout.menuTopPx)
    }

    @Test
    fun rowAndMenuLiftTogetherWhenMenuWouldCrossBottomInset() {
        val layout =
            calculateHoldOverlayLayout(
                previewTopPx = 620f,
                previewHeightPx = 44f,
                menuHeightPx = 240f,
                viewportHeightPx = 800f,
                safeTopPx = 24f,
                safeBottomPx = 24f,
                edgePaddingPx = 14f,
                previewMenuGapPx = 10f,
                previewLiftPx = 4f,
            )

        assertEquals(-152f, layout.previewOffsetPx)
        assertEquals(522f, layout.menuTopPx)
        assertEquals(layout.menuTopPx, 620f + layout.previewOffsetPx + 44f + 10f)
    }

    @Test
    fun bottomRowMenuIsPaintedAndTappableAfterActionsResizeDuringLift() {
        val thread =
            RiverPilotThread(
                "bottom",
                "Build",
                "",
                "",
                Placement.Active,
                0,
                status = ThreadStatus.Idle,
                unread = false,
            )
        val row = ThreadRow("mac", "Studio Mac", true, thread, Attention.Idle, null)
        val editable = mutableStateOf(false)
        var renamed = false
        compose.setContent {
            RiverPilotTheme(dark = false) {
                Box(
                    Modifier.fillMaxSize().padding(14.dp),
                    contentAlignment = Alignment.BottomCenter,
                ) {
                    ThreadRowView(
                        row,
                        depth = 0,
                        showHost = false,
                        online = true,
                        onOpen = {},
                        onAction = {},
                        onRename = if (editable.value) ({ renamed = true }) else null,
                        onPeek = {},
                    )
                }
            }
        }
        compose.mainClock.autoAdvance = false
        compose.onNodeWithTag("thread-bottom").performTouchInput { longClick() }
        compose.mainClock.advanceTimeBy(80)
        compose.runOnUiThread { editable.value = true }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        val overlay = compose.onNodeWithTag("thread-hold-overlay")
        val menu = compose.onNodeWithTag("thread-hold-menu").fetchSemanticsNode().boundsInRoot
        val preview = compose.onNodeWithTag("thread-hold-preview").fetchSemanticsNode().boundsInRoot
        assertTrue(preview.height > 0 && preview.bottom < menu.top)
        val pixels = overlay.captureToImage().toPixelMap()
        assertTrue(menu.bottom <= pixels.height && menu.top > 0)
        // Semantics alone can still report a fully transparent menu as displayed.
        assertTrue(pixels[menu.center.x.toInt(), menu.top.toInt() + 4].alpha > 0.9f)
        compose.onNodeWithText("Rename…").performClick()
        assertTrue(renamed)
        overlay.assertDoesNotExist()
    }

    @Test
    fun longPressLiftsRowIntoOverlayAndDismissesOnScrimOrAction() {
        val thread =
            RiverPilotThread(
                "review",
                "Review build",
                "",
                "",
                Placement.Active,
                0,
                lastUsedAt = "2026-01-15T11:56:00Z",
                status = ThreadStatus.Idle,
                unread = false,
            )
        val row = ThreadRow("mac", "Studio Mac", true, thread, Attention.Idle, null)
        val actions = mutableListOf<Action>()
        compose.setContent {
            RiverPilotTheme {
                Box(Modifier.padding(horizontal = 14.dp, vertical = 48.dp)) {
                    ThreadRowView(
                        row = row,
                        depth = 0,
                        showHost = false,
                        online = true,
                        onOpen = {},
                        onAction = { actions.add(it) },
                    )
                }
            }
        }

        val target = compose.onNodeWithTag("thread-review")
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithTag("thread-hold-overlay").assertIsDisplayed()
        compose.onNodeWithTag("thread-hold-preview").assertIsDisplayed()
        compose.onNodeWithText("Mark as unread").assertIsDisplayed()

        // Tapping the scrim dismisses the overlay without running any action.
        compose.onNodeWithTag("thread-hold-scrim").performClick()
        compose.onNodeWithTag("thread-hold-overlay").assertDoesNotExist()
        assertEquals(emptyList<Action>(), actions)

        // Long-pressing again and choosing an action dismisses and invokes the action.
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Mark as unread").performClick()
        compose.onNodeWithTag("thread-hold-overlay").assertDoesNotExist()
        assertEquals(listOf(Action.SetUnread("review", true)), actions)
    }
}
