package ai.river.pilot.lab

import androidx.activity.compose.setContent
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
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

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w402dp-h874dp-xhdpi")
class ThreadsSceneTest {
    @get:Rule val compose = createAndroidComposeRule<LabActivity>()

    private fun show(id: String) {
        compose.runOnUiThread {
            compose.activity.setContent { SceneHost(SceneCatalog.byId.getValue(id), Display()) }
        }
    }

    @Test
    fun undoRestoresTheMovedRow() {
        show("move-backlog")
        val row = compose.onNodeWithTag("thread-spike")
        row.assertDoesNotExist()
        compose.onNodeWithTag("placement-undo").performClick()
        compose.onNodeWithTag("placement-bar").assertDoesNotExist()
        row.assertIsDisplayed()
    }

    @Test
    fun restoringTheOnlySearchMatchEmptiesTheResult() {
        show("retired-match")
        compose.onNodeWithTag("restore-tokenizer").performClick()
        compose.onNodeWithTag("archive-empty").assertIsDisplayed()
        compose.onNodeWithTag("show-active").performClick()
        compose.onNodeWithTag("thread-chief").assertIsDisplayed()
    }

    @Test
    fun renameUpdatesTheListAfterTheDialogCloses() {
        show("rename-thread")
        compose.onNodeWithTag("rename-field").performTextReplacement("Checkpoint investigation")
        compose.onNodeWithTag("rename-save").assertIsEnabled().performClick()
        compose.onNodeWithTag("rename-field").assertDoesNotExist()
        compose.onNodeWithText("Checkpoint investigation").assertIsDisplayed()
    }

    private fun assertScopeUnavailable(id: String) {
        show(id)
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithTag("resume-all").assertIsNotEnabled()
        compose.onNodeWithTag("stop-all").assertIsNotEnabled()
    }

    @Test fun loadingDisablesScopeActions() = assertScopeUnavailable("threads-loading")

    @Test fun errorDisablesScopeActions() = assertScopeUnavailable("threads-error")

    @Test
    fun retryReplacesTheFailureWithTheSidebar() {
        show("threads-error")
        compose.onNodeWithTag("threads-retry").performClick()
        compose.onNodeWithTag("threads-unavailable").assertDoesNotExist()
        compose.onNodeWithTag("thread-chief").assertIsDisplayed()
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithTag("resume-all").assertIsEnabled().performClick()
        compose.onNodeWithTag("thread-chief").assertIsDisplayed()
    }
}
