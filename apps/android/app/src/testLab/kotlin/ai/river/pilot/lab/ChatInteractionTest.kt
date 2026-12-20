package ai.river.pilot.lab

import ai.river.pilot.kit.RelayClient
import ai.river.pilot.kit.ThreadStore
import ai.river.pilot.ui.LocalMarkdownLinks
import ai.river.pilot.ui.MarkdownLinks
import ai.river.pilot.ui.PictureSource
import ai.river.pilot.ui.clearPictureCache
import ai.river.pilot.ui.primePickedAttachment
import android.graphics.Bitmap
import androidx.activity.compose.setContent
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w402dp-h874dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ChatInteractionTest {
    @get:Rule val compose = createAndroidComposeRule<LabActivity>()

    private fun show(id: String, longText: () -> Boolean = { false }) {
        compose.runOnUiThread {
            compose.activity.setContent {
                SceneHost(SceneCatalog.byId.getValue(id), Display(longText = longText()))
            }
        }
    }

    private fun tag(name: String) = compose.onNodeWithTag(name)

    @Test
    fun closingFilePreviewReturnsToTheConversationWithItsStagedFile() {
        show("file-preview")
        tag("attachment-preview-sheet").assertIsDisplayed()
        compose.onNodeWithText("Checkpoint review", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Close").performClick()
        tag("attachment-preview-sheet").assertDoesNotExist()
        tag("composer").assertIsDisplayed()
        tag("remove-attachment").performClick().assertDoesNotExist()
    }

    @Test
    fun queueEditSurvivesStressLabelsAndSendsIntoTranscript() {
        var longText by mutableStateOf(false)
        show("queue") { longText }
        tag("edit-queued-review1").performClick()
        tag("queued-editor").performTextReplacement("Revised instructions")
        compose.runOnIdle { longText = true }
        tag("save-queued").performClick()
        compose.onNodeWithText("Revised instructions").assertIsDisplayed()
        tag("send-queued-review1").performClick()
        tag("queued-review1").assertDoesNotExist()
        compose.onNodeWithText("Revised instructions").assertIsDisplayed()
    }

    @Test
    @Config(qualifiers = "en-rUS-w320dp-h667dp")
    fun narrowThreadKeepsSeparateHeaderAndComposerTargets() {
        show("dictation-ready")
        fun target(name: String) =
            tag(name).assertIsDisplayed().assertHasClickAction().getBoundsInRoot().also {
                assertTrue("$name is clipped: $it", it.left >= 0.dp && it.right <= 320.dp)
                assertTrue(
                    "$name is too small: $it",
                    it.right - it.left >= 48.dp && it.bottom - it.top >= 48.dp,
                )
            }
        val find = target("find-in-thread")
        val menu = target("thread-menu")
        assertTrue(find.right <= menu.left)
        tag("composer").performClick().performTextReplacement("Check the notes")
        val field = tag("composer").getBoundsInRoot()
        val row = listOf("attach", "composer-model", "dictate", "send").map(::target)
        assertTrue(row.all { it.top >= field.bottom })
        assertTrue(row.zipWithNext().all { (left, right) -> left.right <= right.left })
    }

    @Test
    fun stagedImageOpensFromAboveTheInputAndCanBeRemovedWithoutLosingText() {
        val scope = MainScope()
        val relay =
            RelayClient(
                "wss://pic.invalid/client",
                { error("offline") },
                Dispatchers.Default.limitedParallelism(1),
            )
        val store = ThreadStore(relay, scope, Dispatchers.Default)
        val links = MarkdownLinks(pictures = PictureSource(store, "mac", "/repo"))
        try {
            val png = ByteArrayOutputStream()
            val image = Bitmap.createBitmap(160, 90, Bitmap.Config.ARGB_8888)
            image.compress(Bitmap.CompressFormat.PNG, 100, png)
            image.recycle()
            primePickedAttachment("mac", samplePastedImage, png.toByteArray())
            compose.runOnUiThread {
                compose.activity.setContent {
                    CompositionLocalProvider(LocalMarkdownLinks provides links) {
                        SceneHost(SceneCatalog.byId.getValue("dictation-ready"), Display())
                    }
                }
            }
            // The Lab fixture rejects the first paste and accepts the retry.
            repeat(2) {
                tag("attach").performClick()
                tag("paste-image").performClick()
            }
            val picture = tag("picture").assertIsDisplayed().getBoundsInRoot()
            assertEquals(84.dp, picture.right - picture.left)
            assertEquals(84.dp, picture.bottom - picture.top)
            val field = tag("composer").getBoundsInRoot()
            assertTrue(picture.bottom <= field.top && picture.left < field.left + 12.dp)
            assertTrue(field.bottom <= tag("composer-model").getBoundsInRoot().top)
            val remove = tag("remove-attachment").getBoundsInRoot()
            assertTrue(remove.right <= picture.right && remove.left > picture.left + 42.dp)
            assertTrue(remove.top >= picture.top && remove.bottom < picture.top + 42.dp)
            tag("composer").performTextReplacement("Review this")
            tag("picture").performTouchInput { click() }
            tag("picture-whole").assertIsDisplayed()
            compose.onNodeWithContentDescription("Close image preview").performClick()
            tag("remove-attachment").performTouchInput { click() }
            tag("picture").assertDoesNotExist()
            tag("composer").assertTextContains("Review this")
        } finally {
            clearPictureCache()
            scope.cancel()
        }
    }

    @Test
    fun dictationCanBeAbandonedOrAcceptedWithoutMicrophoneAccess() {
        show("dictation-ready")
        tag("dictate").performClick()
        tag("dictation-cancel").performClick()
        tag("composer").assertTextContains("")
        tag("dictate").performClick()
        tag("dictation-done").performClick()
        tag("composer").assertTextContains("Check the final run")
    }

    @Test
    fun waitingQuestionBecomesRecordedAnswer() {
        show("question")
        tag("option-Step 48,000").performClick()
        tag("answer").performClick()
        tag("docked-question").assertDoesNotExist()
        tag("answered-restart-question").assertIsDisplayed()
    }
}
