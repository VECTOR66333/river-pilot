package ai.river.pilot.ui

import android.app.Application
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

class PilotMenuTest {
    private val window = IntSize(400, 800)
    private val position = MenuPosition(gap = 6, margin = 12, insets = IntRect(0, 24, 0, 32))

    @Test
    fun topRightAndBottomRightMenusAlignTheirCardWithTheTrigger() {
        val menu = IntSize(300, 340)
        val top = IntRect(340, 28, 384, 72)
        val bottom = IntRect(340, 700, 384, 744)
        assertEquals(
            IntOffset(96, 66),
            position.calculatePosition(top, window, LayoutDirection.Ltr, menu),
        )
        assertEquals(
            IntOffset(96, 366),
            position.calculatePosition(bottom, window, LayoutDirection.Ltr, menu),
        )
    }

    @Test
    fun expansionOriginTracksTheButtonWhenFlippedMirroredOrClamped() {
        var origin = TransformOrigin.Center
        val provider = position.copy(onOrigin = { origin = it })
        val menu = IntSize(300, 340)
        provider.calculatePosition(IntRect(340, 28, 384, 72), window, LayoutDirection.Ltr, menu)
        assertEquals(TransformOrigin(254f / 276, 0f), origin)
        provider.calculatePosition(IntRect(16, 700, 60, 744), window, LayoutDirection.Rtl, menu)
        assertEquals(TransformOrigin(22f / 276, 1f), origin)
        provider.calculatePosition(
            IntRect(156, 300, 200, 344),
            window,
            LayoutDirection.Ltr,
            IntSize(400, 744),
        )
        assertEquals(TransformOrigin(166f / 376, 286f / 720), origin)
    }

    @Test
    fun menuMirrorsItsPreferredEdgeAndClampsLongListsInsideSystemBars() {
        val trigger = IntRect(156, 300, 200, 344)
        val small = IntSize(120, 96)
        assertEquals(144, position.calculatePosition(trigger, window, LayoutDirection.Ltr, small).x)
        assertEquals(92, position.calculatePosition(trigger, window, LayoutDirection.Rtl, small).x)
        val tall = IntSize(400, 744)
        assertEquals(
            IntOffset(0, 24),
            position.calculatePosition(trigger, window, LayoutDirection.Rtl, tall),
        )
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w400dp-h800dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PilotMenuAnimationTest {
    @get:Rule val compose = createComposeRule()

    @Test
    fun opensFromTopRightWithoutReplayingOnPageChange() {
        val open = mutableStateOf(false)
        val second = mutableStateOf(false)
        compose.setContent {
            RiverPilotTheme {
                Box(Modifier.fillMaxSize().padding(16.dp), contentAlignment = Alignment.TopEnd) {
                    Box(Modifier.size(44.dp)) {
                        PilotMenu(open.value, { open.value = false }, page = second.value) {
                            PilotMenuItem(null, "Action", Modifier.testTag("action")) {
                                open.value = false
                            }
                        }
                    }
                }
            }
        }
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { open.value = true }
        compose.mainClock.advanceTimeByFrame()
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(80)
        val action = compose.onNodeWithTag("action", useUnmergedTree = true)
        val growing = action.fetchSemanticsNode().boundsInRoot
        compose.mainClock.advanceTimeBy(300)
        val full = action.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue(growing.width > 0 && growing.width < full.width)
        assertTrue(growing.height > 0 && growing.height < full.height)
        assertTrue(growing.left - full.left > full.right - growing.right)
        assertTrue(full.bottom - growing.bottom > growing.top - full.top)
        compose.runOnUiThread { second.value = true }
        compose.mainClock.advanceTimeByFrame()
        assertEquals(full, action.fetchSemanticsNode().boundsInRoot)
        action.performClick()
        compose.mainClock.advanceTimeBy(112)
        val shrinking = action.fetchSemanticsNode().boundsInRoot
        assertTrue(shrinking.width > 0 && shrinking.width < full.width)
        assertTrue(shrinking.height > 0 && shrinking.height < full.height)
        assertTrue(shrinking.left - full.left > full.right - shrinking.right)
        assertTrue(full.bottom - shrinking.bottom > shrinking.top - full.top)
        compose.mainClock.advanceTimeBy(200)
        compose.mainClock.autoAdvance = true
        action.assertDoesNotExist()
    }
}
