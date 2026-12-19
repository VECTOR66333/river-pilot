package ai.river.pilot.ui

import ai.river.pilot.kit.Attention
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadRow
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.WarpSection
import android.app.Application
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
class ThreadSidebarLayoutTest {
    @get:Rule val compose = createComposeRule()
    private val thread =
        RiverPilotThread(
            "review",
            "Review build",
            "",
            "",
            Placement.Active,
            0,
            lastUsedAt = "2024-03-07T12:00:00Z",
            status = ThreadStatus.Idle,
            unread = false,
        )
    private val row = ThreadRow("mac", "Studio Mac", true, thread, Attention.Idle, null)

    @Test
    fun openWarpMenuCannotRetargetAnotherComputer() {
        val section =
            mutableStateOf(
                WarpSection("shared", "mac", "warp", Placement.Active, "Project", 3, listOf(row))
            )
        compose.setContent {
            RiverPilotTheme {
                ProjectHeader(
                    section.value,
                    canArrange = true,
                    liveHosts = setOf(row.hostId),
                    onToggle = {},
                    onRename = {},
                    arrange = {},
                )
            }
        }
        compose.onNodeWithTag("arrange-warp").performClick()
        compose.onNodeWithText("Rename warp…").assertIsDisplayed()
        compose.runOnIdle { section.value = section.value.copy(hostId = "other") }
        compose.onNodeWithText("Rename warp…").assertDoesNotExist()
        compose.onNodeWithText("Arrange warps…").assertDoesNotExist()
        compose.onNodeWithTag("arrange-warp").assertIsDisplayed()
    }

    private fun layout(text: String): TextLayoutResult {
        val results = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText(text, useUnmergedTree = true).performSemanticsAction(
            SemanticsActions.GetTextLayoutResult
        ) {
            it(results)
        }
        return results.single()
    }

    @Test
    fun quietProjectUsesTheAvailableWidthAndAWorkingCountFitsAtLargeType() {
        val title = "Android chat and startup review"
        val section =
            mutableStateOf(
                WarpSection("project", "mac", "warp", Placement.Active, title, 3, listOf(row))
            )
        val scale = mutableFloatStateOf(1f)
        compose.setContent {
            CompositionLocalProvider(
                LocalDensity provides Density(LocalDensity.current.density, scale.floatValue)
            ) {
                RiverPilotTheme {
                    Box(Modifier.width(360.dp)) {
                        ProjectHeader(
                            section.value,
                            canArrange = true,
                            liveHosts = setOf(row.hostId),
                            onToggle = {},
                            arrange = {},
                        )
                    }
                }
            }
        }
        val quietTitle = layout(title)
        assertEquals(1, quietTitle.lineCount)
        assertFalse(
            "The whole project name fits at the default text size",
            quietTitle.isLineEllipsized(0),
        )

        compose.runOnIdle {
            val running =
                row.copy(
                    thread = thread.copy(status = ThreadStatus.Running),
                    attention = Attention.Running,
                )
            section.value = section.value.copy(rows = listOf(running))
            scale.floatValue = 1.8f
        }
        val largeTitle = layout(title)
        assertTrue("The title wraps at the user's text size", largeTitle.lineCount > 1)
        assertFalse(
            "The wrapped project name is readable",
            largeTitle.isLineEllipsized(largeTitle.lineCount - 1),
        )
        compose.onNodeWithText("1", useUnmergedTree = true).assertIsDisplayed()
    }

    @Test
    fun onlyRetirementUsesTheDestructiveMenuColor() {
        var destructive = Color.Unspecified
        compose.setContent {
            RiverPilotTheme {
                val error = MaterialTheme.colorScheme.error
                SideEffect { destructive = error }
                ThreadRowView(
                    row,
                    depth = 0,
                    showHost = false,
                    online = true,
                    onOpen = {},
                    onAction = {},
                    canEditPlacement = true,
                    onSetPlacement = {},
                )
            }
        }
        compose.onNodeWithTag("thread-review").performSemanticsAction(SemanticsActions.OnLongClick)
        assertEquals(destructive, layout("Retire").layoutInput.style.color)
        assertFalse(destructive == layout("Move to Backlog").layoutInput.style.color)
    }

    @Test
    fun compactRowsKeepActivityAndMoveBothBadgesBelowLargeText() {
        val title = "A long review title that wraps across several lines of the sidebar"
        val activity = "Reviewing the change"
        val compact = mutableStateOf(false)
        val scale = mutableFloatStateOf(1f)
        val pr =
            DashboardPR(
                "p",
                "https://example.invalid/p",
                12,
                thread.id,
                threadTitle = title,
                title = title,
                state = "open",
                autoMerge = false,
            )
        compose.setContent {
            CompositionLocalProvider(
                LocalDensity provides Density(LocalDensity.current.density, scale.floatValue)
            ) {
                RiverPilotTheme {
                    Box(Modifier.width(300.dp)) {
                        ThreadRowView(
                            row.copy(
                                thread = thread.copy(title = title, delegate = true, unread = true),
                                activity = activity,
                            ),
                            depth = 0,
                            showHost = false,
                            online = true,
                            onOpen = {},
                            onAction = {},
                            pullRequest = pr,
                            waiting = 12,
                            compact = compact.value,
                        )
                    }
                }
            }
        }
        val button = compose.onNodeWithTag("thread-review")
        val state = button.fetchSemanticsNode().config[SemanticsProperties.StateDescription]
        assertTrue(state.contains("Chief of Staff"))
        assertTrue(state.contains("Unread"))
        assertTrue(state.contains("12 waiting"))
        assertTrue(state.contains("Pull request 12"))
        val normal = button.fetchSemanticsNode().boundsInRoot
        compose.runOnIdle { compact.value = true }
        val dense = button.fetchSemanticsNode().boundsInRoot
        assertTrue(dense.height < normal.height)
        assertTrue(dense.height >= 48 * compose.density.density)
        assertEquals(1, layout(title).lineCount)
        compose.onNodeWithText(activity, useUnmergedTree = true).assertIsDisplayed()
        val icon = compose.onNodeWithTag("thread-pr", useUnmergedTree = true)
        val count = compose.onNodeWithText("12", useUnmergedTree = true)
        val label = compose.onNodeWithText(title, useUnmergedTree = true)
        assertTrue(
            label.fetchSemanticsNode().boundsInRoot.right <=
                icon.fetchSemanticsNode().boundsInRoot.left
        )
        compose.runOnIdle { scale.floatValue = 1.8f }
        assertEquals(2, layout(title).lineCount)
        val detail = compose.onNodeWithText(activity, substring = true, useUnmergedTree = true)
        val prBounds = icon.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val countBounds = count.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue(detail.fetchSemanticsNode().boundsInRoot.bottom <= prBounds.top)
        assertTrue(prBounds.right < countBounds.left)
        assertTrue(countBounds.right <= button.fetchSemanticsNode().boundsInRoot.right)
    }

    @Test
    fun timestampMovesFromTheTrailingEdgeToTheDetailAtLargeType() {
        val scale = mutableFloatStateOf(1f)
        compose.setContent {
            CompositionLocalProvider(
                LocalDensity provides Density(LocalDensity.current.density, scale.floatValue)
            ) {
                RiverPilotTheme {
                    ThreadRowView(
                        row,
                        depth = 0,
                        showHost = true,
                        online = true,
                        onOpen = {},
                        onAction = {},
                    )
                }
            }
        }
        val button = compose.onNodeWithTag("thread-review")
        val bounds = button.fetchSemanticsNode().boundsInRoot
        val texts = button.fetchSemanticsNode().config[SemanticsProperties.Text].map { it.text }
        val time = texts.single { it != thread.title && it != row.hostName }
        val stamp =
            compose.onNodeWithText(time, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        val title =
            compose
                .onNodeWithText(thread.title, useUnmergedTree = true)
                .fetchSemanticsNode()
                .boundsInRoot
        assertEquals(
            "Title inset in dp",
            42f,
            (title.left - bounds.left) / compose.density.density,
            1f,
        )
        assertEquals(
            "Time inset in dp",
            16f,
            (bounds.right - stamp.right) / compose.density.density,
            1f,
        )

        compose.runOnIdle { scale.floatValue = 1.8f }
        val detail = compose.onNodeWithText("${row.hostName} · $time", useUnmergedTree = true)
        detail.assertIsDisplayed()
        val largeTitle =
            compose
                .onNodeWithText(thread.title, useUnmergedTree = true)
                .fetchSemanticsNode()
                .boundsInRoot
        assertTrue(
            "The title and metadata occupy separate lines",
            detail.fetchSemanticsNode().boundsInRoot.top >= largeTitle.bottom,
        )
    }
}
