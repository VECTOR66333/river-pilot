package ai.river.pilot.lab

import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextReplacement
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w402dp-h874dp-notnight-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DashboardSceneTest {
    @get:Rule val compose = createAndroidComposeRule<LabActivity>()
    private var reset by mutableIntStateOf(0)

    private fun show(id: String) {
        compose.runOnUiThread {
            compose.activity.setContent {
                SceneHost(SceneCatalog.byId.getValue(id), Display(), reset)
            }
        }
    }

    private fun tag(name: String) = compose.onNodeWithTag(name, useUnmergedTree = true)

    @Test
    fun searchRetainsQueryOnReturnFromTheOwnerBlockedPlan() {
        show("search-empty")
        tag("search-empty").assertIsDisplayed()
        tag("search-field").performTextReplacement("restart")
        tag("search-document-plan-restart").performScrollTo().performClick()
        tag("plan-build").assertIsNotEnabled()
        tag("doc-back").performClick()
        tag("search-document-plan-restart").assertIsDisplayed()
        compose.runOnIdle { reset++ }
        tag("search-empty").assertIsDisplayed()
    }

    @Test
    fun archiveChangesTheGridAndReaderCanSwitchFormats() {
        show("brief-menu")
        tag("brief-toggle-archive").performClick()
        tag("brief-brief-restart").assertDoesNotExist()
        tag("brief-filter-Archived").performClick()
        tag("brief-brief-restart").performClick()
        tag("brief-rich").assertIsDisplayed()
        compose.onNodeWithText("Markdown").performClick()
        tag("brief-text").assertIsDisplayed()
        tag("brief-rich").assertDoesNotExist()
        tag("doc-back").performClick()
        tag("brief-filter-Archived").assertIsSelected()
    }

    @Test
    fun startingBuildChangesOnlyTheCurrentSession() {
        show("build-confirm")
        tag("plan-build-confirm").performClick()
        tag("plan-build-caption").assertIsDisplayed()
        tag("plan-build").assertDoesNotExist()
        compose.runOnIdle { reset++ }
        tag("plan-build-cancel").performClick()
        tag("plan-build").assertIsEnabled()
    }

    @Test
    fun cancellingTheMergeSheetPreservesTheReaderAndUnderlyingList() {
        show("merge-commit")
        tag("pr-method-merge").assertIsSelected()
        tag("pr-merge-cancel").performClick()
        tag("pr-merge-result").assertDoesNotExist()
        tag("pr-merge").assertIsEnabled().performClick()
        tag("pr-method-squash").assertIsSelected()
        tag("pr-merge-cancel").performClick()
        tag("pr-detail-done").performClick()
        tag(dashboardReady("prs")).assertIsDisplayed()
    }

    @Test
    fun mergeChoiceAndOutcomeResetTogether() {
        show("merge-rebase")
        tag("pr-method-rebase").assertIsSelected()
        tag("pr-method-merge").performScrollTo().performClick()
        tag("pr-method-merge").assertIsSelected()
        tag("pr-merge-confirm").performClick()
        tag("pr-merge-result").assertIsDisplayed()
        tag("pr-detail-done").performClick()
        tag(dashboardReady("prs")).assertDoesNotExist()
        compose.runOnIdle { reset++ }
        tag("pr-method-rebase").assertIsSelected()
    }

    @Test
    fun logStartsAtTheSecondMatchingLineAndRespondsToEdits() {
        show("check-search")
        tag("pr-log-match").assertTextEquals("2 of 2")
        tag("pr-log-search").performTextReplacement("unmatched")
        tag("pr-log-no-match").assertIsDisplayed()
        tag("pr-detail-done").performClick()
        tag("pr-check-0").assertIsEnabled()
    }
}
