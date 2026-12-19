package ai.river.pilot.ui

import ai.river.pilot.kit.ThreadKey
import android.app.Application
import android.view.MotionEvent
import androidx.compose.material3.Text
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertHeightIsAtLeast
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowDialog

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w320dp-h480dp")
class CompactDialogTest {
    @get:Rule val compose = createComposeRule()

    @Test
    fun tappingBesideTheCardDismissesWithoutConfirming() {
        var dismissals = 0
        compose.setContent {
            RiverPilotTheme {
                CompactDialog(onDismissRequest = { dismissals++ }, title = "Review changes") {
                    DialogAction("Confirm", { error("Unexpected confirmation") }, primary = true)
                }
            }
        }
        compose.runOnIdle {
            val dialog = ShadowDialog.getLatestDialog()
            val decor = checkNotNull(dialog.window).decorView
            // On this 320 dp screen, tap halfway into the 20 dp left gutter.
            val x = decor.width / 2f - 150f * decor.resources.displayMetrics.density
            val y = decor.height / 2f
            for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                val event = MotionEvent.obtain(0, 0, action, x, y, 0)
                dialog.dispatchTouchEvent(event)
                event.recycle()
            }
        }
        compose.runOnIdle { assertEquals(1, dismissals) }
    }

    @Test
    fun renameValidatesKeyboardSubmissionAndKeepsTheDraftForRetry() {
        val first = CompletableDeferred<Boolean>()
        val titles = mutableListOf<String>()
        var closed = false
        compose.setContent {
            RiverPilotTheme(readingPercent = 150) {
                RenameThreadForm(ThreadKey("mac", "test"), "Old title", true, { closed = true }) {
                    titles.add(it)
                    if (titles.size == 1) first.await() else true
                }
            }
        }
        val field = compose.onNodeWithTag("rename-field")
        val save = compose.onNodeWithTag("rename-save")
        field.assertIsFocused().performImeAction()
        compose
            .onNodeWithContentDescription("Clear title")
            .assertHeightIsAtLeast(48.dp)
            .performClick()
        field.assertIsFocused().assertTextContains("").performImeAction()
        save.assertIsNotEnabled()
        compose.runOnIdle { assertTrue(titles.isEmpty()) }
        field.performTextReplacement("  New title  ")
        field.performImeAction()
        save.assertIsNotEnabled()
        compose.runOnIdle {
            assertEquals(listOf("New title"), titles)
            first.complete(false)
        }
        field.assertTextContains("  New title  ")
        save.assertIsEnabled().performClick()
        compose.runOnIdle {
            assertEquals(listOf("New title", "New title"), titles)
            assertTrue(closed)
        }
    }

    @Test
    fun renameSubmitsTheLastEditEvenWhenDoneArrivesBeforeRecomposition() {
        val titles = mutableListOf<String>()
        compose.setContent {
            RiverPilotTheme {
                RenameThreadForm(ThreadKey("mac", "test"), "Old title", true, {}) { titles.add(it) }
            }
        }
        val field = compose.onNodeWithTag("rename-field")
        field.performTextReplacement("Partial")
        val actions = field.fetchSemanticsNode().config
        compose.runOnIdle {
            // The keyboard can commit a suggestion and send Done in the same frame.
            checkNotNull(actions[SemanticsActions.SetText].action)(AnnotatedString("  Final  "))
            checkNotNull(actions[SemanticsActions.OnImeAction].action)()
        }
        compose.runOnIdle { assertEquals(listOf("Final"), titles) }
    }

    @Test
    fun longBodyAndWrappedActionsRemainIndependentlyReachable() {
        var confirmed = false
        compose.setContent {
            RiverPilotTheme(readingPercent = 150) {
                CompactDialog(
                    onDismissRequest = {},
                    title = "Review changes",
                    text = {
                        assertEquals(1.5f, LocalDensity.current.fontScale, 0.01f)
                        repeat(40) { Text("Item $it") }
                        Text("Last item")
                    },
                ) {
                    DialogAction("Cancel", {})
                    DialogAction("Confirm changes", { confirmed = true }, primary = true)
                }
            }
        }
        val last = compose.onNodeWithText("Last item")
        val confirm = compose.onNodeWithText("Confirm changes")
        last.assertIsNotDisplayed()
        compose.onNodeWithText("Cancel").assertIsDisplayed().assertHeightIsAtLeast(48.dp)
        confirm.assertIsDisplayed().assertHeightIsAtLeast(48.dp)
        last.performScrollTo().assertIsDisplayed()
        confirm.assertIsDisplayed().performClick()
        compose.runOnIdle { assertTrue(confirmed) }
    }
}
