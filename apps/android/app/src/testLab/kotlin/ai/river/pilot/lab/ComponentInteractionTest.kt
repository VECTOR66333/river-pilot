package ai.river.pilot.lab

import androidx.activity.compose.setContent
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w402dp-h874dp-xhdpi")
class ComponentInteractionTest {
    @get:Rule val compose = createAndroidComposeRule<LabActivity>()

    private val reset = mutableIntStateOf(0)

    private fun show(id: String) {
        compose.runOnUiThread {
            compose.activity.setContent {
                SceneHost(SceneCatalog.byId.getValue(id), Display(), reset.intValue)
            }
        }
    }

    @Test
    fun removingStagedFileKeepsSentCopyAndResetClosesThePreview() {
        show("component-attachments")
        val remove = compose.onAllNodesWithTag("remove-attachment")
        remove.assertCountEquals(4)[0].performClick()
        remove.assertCountEquals(3)
        val sent = compose.onAllNodes(hasTestTag("attachment-card") and hasClickAction())
        sent.assertCountEquals(4)[0].performClick()
        val sheet = compose.onNodeWithTag("attachment-preview-sheet")
        sheet.assertIsDisplayed()
        compose.onNodeWithTag("picture-whole").assertIsDisplayed()
        compose.runOnIdle { reset.intValue++ }
        sheet.assertDoesNotExist()
        remove.assertCountEquals(4)
    }

    @Test
    fun retryShowsTheRecoveredRow() {
        show("component-feedback")
        compose.onNodeWithTag("sync-banner-retry").performClick()
        compose.onNodeWithTag("sync-banner-retry").assertDoesNotExist()
        compose.onNodeWithTag("thread-lab-row").assertIsDisplayed()
    }

    @Test
    fun historyMenuLoadsTheEarlierMessageAndRemovesTheAction() {
        show("component-cards")
        compose.onNodeWithTag("component-menu").performClick()
        compose.onNodeWithTag("menu-load-earlier").performClick()
        compose.onNodeWithTag("component-earlier").assertIsDisplayed()
        compose.onNodeWithTag("component-menu").performClick()
        compose.onNodeWithTag("menu-documents").assertIsDisplayed()
        compose.onNodeWithTag("menu-load-earlier").assertDoesNotExist()
    }

    @Test
    fun eachComponentExposesItsReadyElementAndSwitchingDropsSelection() {
        val row = SceneCatalog.byId.getValue("thread-row")
        val current = mutableStateOf(row)
        compose.runOnUiThread {
            compose.activity.setContent { SceneHost(current.value, Display()) }
        }
        val thread = compose.onNodeWithTag(row.readyTag)
        thread.performClick().assertIsSelected()
        for (scene in SceneCatalog.scenes.filter { it.group == Group.Components && it != row }) {
            compose.runOnIdle { current.value = scene }
            compose.onNodeWithTag(scene.readyTag).assertIsDisplayed()
        }
        compose.runOnIdle { current.value = row }
        thread.performClick().assertIsSelected()
    }
}
