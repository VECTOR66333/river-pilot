package ai.river.pilot.lab

import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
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
