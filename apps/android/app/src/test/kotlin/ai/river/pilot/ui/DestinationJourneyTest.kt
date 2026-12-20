package ai.river.pilot.ui

import ai.river.pilot.kit.Attachment
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.NewThreadOptions
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RemoteFolder
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.toJson
import android.app.Application
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.unit.dp
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import java.util.concurrent.LinkedBlockingQueue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowDialog

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w400dp-h800dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DestinationJourneyTest : RiverPilotJourneyBase() {
    private fun node(tag: String) = compose.onNodeWithTag(tag)

    private fun draft() {
        node("new-message").performClick()
        settled { model.messageDraft(null).ready }
        node("new-message-text").performTextInput("Check the changes")
    }

    @Test
    fun keyboardExpandsMediumComposerAndKeepsSendAboveTheInsets() {
        connect()
        draft()
        val list = node("new-message-list")
        val medium = list.getBoundsInRoot().top
        assertTrue(medium >= 400.dp)
        compose.runOnUiThread {
            val view = checkNotNull(ShadowDialog.getLatestDialog().window).decorView
            val height = (view.resources.displayMetrics.density * 300).toInt()
            val keyboard =
                WindowInsetsCompat.Builder()
                    .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, height))
                    .build()
            ViewCompat.dispatchApplyWindowInsets(view, keyboard)
        }
        compose.waitForIdle()
        assertTrue(list.getBoundsInRoot().top < medium)
        val send = node("new-message-send").assertIsDisplayed().assertIsEnabled()
        assertTrue(send.getBoundsInRoot().bottom <= 500.dp)
        node("new-message-text").assertTextContains("Check the changes")
    }

    @Test
    fun switchingSimilarComputersNeedsConfirmationAndLeavesTheFilterAlone() {
        connect()
        host.secondName = model.store.host(host.id)!!.name
        host.snapshotOverride = { owner, base ->
            if (owner == host.id) base
            else {
                val rows =
                    base.getValue("threads").jsonArray.map {
                        JsonObject(it.jsonObject + ("cwd" to JsonPrimitive("/other/code")))
                    }
                JsonObject(base + ("threads" to JsonArray(rows)))
            }
        }
        host.publishMacs(includeSecond = true)
        settled { model.store.host(host.secondHost)?.hasCurrentSnapshot == true }
        val filter = model.orderingHost
        draft()
        val original = NewThreadOptions(host.id, cwd = "/first/repo", createWorktree = true)
        compose.runOnIdle { model.messageDraft(null).creation = original }
        node("new-thread-computer").performClick()
        settled {
            compose
                .onAllNodesWithText("/other/code", substring = true)
                .fetchSemanticsNodes()
                .isNotEmpty()
        }
        node("new-thread-computer-${host.id}").assertTextContains("/first/repo")
        node("new-thread-computer-${host.secondHost}")
            .assertTextContains("/other/code", substring = true)
            .performClick()
        assertEquals(original, model.messageDraft(null).creation)
        compose.onNodeWithText("Change computer").performClick()
        assertEquals(NewThreadOptions(host.secondHost), model.messageDraft(null).creation)
        assertEquals(filter, model.orderingHost)
        node("new-message-text").assertTextContains("Check the changes")
        assertTrue(host.creations.isEmpty())
    }

    @Test
    @Config(qualifiers = "w320dp-h540dp")
    fun computerSheetCanCancelOrChooseAQueuedHostAtLargeType() {
        val hosts = List(10) { HostState("host$it", "Computer $it", false, 0) }
        val options = NewThreadOptions(hosts.first().id)
        var changed: String? = null
        compose.setContent {
            RiverPilotTheme(readingPercent = 200) {
                ComputerChoice(
                    hosts,
                    options,
                    false,
                    true,
                    availability = {
                        if (it == hosts.last()) ComputerAvailability.Queued
                        else ComputerAvailability.Unavailable
                    },
                ) {
                    changed = it
                }
            }
        }
        node("new-thread-computer").performClick()
        node("new-thread-computer-host0").assertIsSelected().assertIsNotEnabled()
        node("new-thread-computer-cancel").performClick()
        node("new-thread-computer-host0").assertDoesNotExist()
        assertNull(changed)
        node("new-thread-computer").performClick()
        node("new-thread-computer-host9").performScrollTo().assertIsDisplayed().performClick()
        assertEquals("host9", changed)
    }

    @Test
    fun offlineComputersWithMatchingNamesKeepTheirIdentityAndQueueStatus() {
        val snapshot = snapshotWithFolder("/shared/work")
        val hosts = listOf("east", "west").map { HostState(it, "Studio", false, 0, snapshot) }
        var chosen: String? = null
        compose.setContent {
            RiverPilotTheme {
                ComputerChoice(
                    hosts,
                    null,
                    false,
                    true,
                    availability = { ComputerAvailability.Queued },
                ) {
                    chosen = it
                }
            }
        }
        node("new-thread-computer").performClick()
        settled {
            compose
                .onAllNodesWithText("/shared/work", substring = true)
                .fetchSemanticsNodes()
                .size == 2
        }
        for (host in hosts) {
            node("new-thread-computer-${host.id}")
                .assertTextContains("/shared/work", substring = true)
                .assertTextContains(host.id)
                .assertTextContains("Starts when it reconnects")
        }
        node("new-thread-computer-west").performClick()
        assertEquals("west", chosen)
    }

    private fun snapshotWithFolder(path: String): Snapshot {
        val thread =
            RiverPilotThread(
                "t",
                "Work",
                path,
                "m",
                Placement.Active,
                0,
                status = ThreadStatus.Idle,
                unread = false,
            )
        return Snapshot(listOf(thread), emptyList(), emptyList(), emptyMap())
    }

    @Test
    @Config(qualifiers = "w360dp-h480dp")
    fun attemptedStartWarningPrecedesALongScrollableComputerPath() {
        val path = "/checkout".repeat(48)
        val snapshot = snapshotWithFolder(path)
        val mac = HostState("mac", "Mac", true, 0)
        val vm = HostState("vm", "VM", true, 0, snapshot)
        var changed: String? = null
        compose.setContent {
            RiverPilotTheme {
                ComputerChoice(
                    listOf(mac, vm),
                    NewThreadOptions(mac.id),
                    attempted = true,
                    enabled = true,
                    availability = { ComputerAvailability.Ready },
                ) {
                    changed = it
                }
            }
        }
        node("new-thread-computer").performClick()
        node("new-thread-computer-vm").performClick()
        val warning = compose.onNodeWithText("may already have started", substring = true)
        warning.assertIsDisplayed()
        val folder = compose.onNodeWithText(path, substring = true)
        settled {
            compose.onAllNodesWithText(path, substring = true).fetchSemanticsNodes().size == 1
        }
        assertTrue(warning.getBoundsInRoot().top < folder.getBoundsInRoot().top)
        folder.performScrollTo().assertIsDisplayed()
        warning.performScrollTo().assertIsDisplayed()
        assertNull(changed)
        compose.onNodeWithText("Change computer").performClick()
        assertEquals("vm", changed)
    }

    @Test
    fun promptAndAttachmentsStayTogetherAndWorktreeEditsDoNotRetargetFiles() {
        connect()
        draft()
        val folder = node("new-thread-folder").assertIsDisplayed().getBoundsInRoot()
        val editor = node("new-message-text").assertIsDisplayed().getBoundsInRoot()
        val attach = node("new-thread-attach").assertIsDisplayed().getBoundsInRoot()
        val worktree = node("new-thread-worktree").assertIsDisplayed().getBoundsInRoot()
        assertTrue(editor.top >= folder.bottom && editor.top - folder.bottom < 12.dp)
        assertTrue(attach.top >= editor.bottom && attach.top - editor.bottom < 12.dp)
        val modelButton = node("new-thread-model").assertIsDisplayed().getBoundsInRoot()
        val send = node("new-message-send").assertIsDisplayed().getBoundsInRoot()
        assertTrue(modelButton.left >= attach.right && modelButton.right <= send.left)
        assertTrue(modelButton.top >= editor.bottom && send.top >= editor.bottom)
        assertTrue(worktree.top >= attach.bottom)
        val file = Attachment("/saved/a", "a.pdf", "application/pdf")
        compose.runOnIdle { model.messageDraft(null).attachments = listOf(file) }
        node("attachments").assertIsDisplayed()
        node("new-thread-computer").assertIsNotEnabled()
        node("new-thread-worktree").performScrollTo().assertIsDisplayed().performClick()
        node("new-thread-branch")
            .performScrollTo()
            .assertIsDisplayed()
            .performTextInput("feature/check")
        assertEquals("feature/check", model.messageDraft(null).creation?.branch)
        node("new-thread-worktree").performScrollTo().assertIsDisplayed().performClick()
        assertEquals(NewThreadOptions(host.id), model.messageDraft(null).creation)
        assertEquals(listOf(file), model.messageDraft(null).attachments)
        node("new-message-text").assertTextContains("Check the changes")
        assertTrue(host.creations.isEmpty())
    }

    @Test
    fun newThreadDoesNotListExistingRecipients() {
        connect()
        draft()
        val title = checkNotNull(model.store.host(host.id)?.thread(host.runningThread)).title
        node("new-thread-folder").assertIsDisplayed()
        compose
            .onNode(hasText(title) and hasAnyAncestor(hasTestTag("new-message-list")))
            .assertDoesNotExist()
        node("new-message-text").assertTextContains("Check the changes")
    }

    @Test
    fun legacyDestinationListReturnsToTheEditorWithoutLosingTheDraft() {
        connect(newThreads = false)
        val thread = checkNotNull(model.store.host(host.id)?.thread(host.runningThread))
        host.snapshotOverride = { _, base ->
            val extra =
                List(32) { index ->
                    thread
                        .copy(
                            id = "other-$index",
                            title = "Project $index",
                            cwd = "/projects/$index",
                            position = 50 + index,
                        )
                        .toJson()
                }
            JsonObject(base + ("threads" to JsonArray(base.getValue("threads").jsonArray + extra)))
        }
        compose.runOnIdle { model.store.resync(host.id) }
        settled { model.store.host(host.id)?.thread("other-31") != null }
        draft()
        val target = hasText("Project 31")
        node("new-message-list").performScrollToNode(target)
        compose.onNode(target and hasAnyAncestor(hasTestTag("new-message-list"))).performClick()
        node("new-message-text").assertIsDisplayed().assertTextContains("Check the changes")
        compose.onNodeWithText("/projects/31", substring = true).assertIsDisplayed()
        node("new-thread-attach").assertDoesNotExist()
        node("clear-recipient").performClick()
        node("new-message-text").assertTextContains("Check the changes")
        node("new-thread-folder").assertDoesNotExist()
        assertNull(model.messageDraft(null).creation)
        assertTrue(host.sends.isEmpty() && host.creations.isEmpty())
    }

    @Test
    fun onlyConfirmCommitsTheReturnedPathEvenAfterScrollingAndALateReply() {
        connect()
        val calls = LinkedBlockingQueue<Pair<String, String?>>()
        val child = CompletableDeferred<RemoteFolder>()
        host.replyToCall = { owner, name, args ->
            if (name != "list_dir") null
            else {
                val path = args["path"]?.jsonPrimitive?.content
                calls.add(owner to path)
                when (path) {
                    null,
                    "/projects" ->
                        RemoteFolder(
                            "/projects",
                            List(80) { RemoteFolder.Entry("repo-$it", "/projects/repo-$it", true) },
                        )
                    "/projects/repo-79" -> child.await()
                    else -> error("Unexpected path $path")
                }.toJson()
            }
        }
        draft()
        val original = model.messageDraft(null).creation
        node("new-thread-folder").performClick()
        node("recent-folder-search").assertIsDisplayed()
        node("folder-confirm").assertDoesNotExist()
        assertTrue(calls.isEmpty())
        node("folder-browse").performClick()
        waitFor("folder-children")
        node("recent-folder-search").assertDoesNotExist()
        node("folder-children").performScrollToIndex(79)
        node("folder-path").assertIsDisplayed().assertTextContains("/projects")
        node("folder-confirm").assertIsDisplayed()
        compose.onNodeWithText("repo-79 · Git").performClick()
        settled { calls.size == 2 }
        node("folder-confirm").assertDoesNotExist()
        assertEquals(original, model.messageDraft(null).creation)
        child.complete(RemoteFolder("/projects/resolved"))
        waitFor("folder-up")
        node("folder-path").assertTextContains("/projects/resolved")
        node("folder-up").performClick()
        settled { calls.size == 3 }
        waitFor("folder-children")
        node("folder-children").performScrollToIndex(79)
        compose.onNodeWithText("repo-79 · Git").performClick()
        settled { calls.size == 4 }
        settled {
            compose.onAllNodesWithText("/projects/resolved").fetchSemanticsNodes().isNotEmpty()
        }
        assertEquals(original, model.messageDraft(null).creation)
        node("folder-confirm").performClick()
        val path = "/projects/resolved"
        assertEquals(original?.copy(cwd = path), model.messageDraft(null).creation)
        node("new-thread-folder").assertTextContains(path)
        assertEquals(
            listOf(null, "/projects/repo-79", "/projects", "/projects/repo-79").map {
                host.id to it
            },
            calls.toList(),
        )
        assertTrue(host.creations.isEmpty())
    }

    @Test
    @Config(qualifiers = "w360dp-h400dp")
    fun shortModelSheetKeepsSearchResultsAndDraftActionsReachableWithoutChangingLiveSettings() {
        connect()
        draft()
        val original = model.messageDraft(null).creation
        node("new-thread-model").performScrollTo().performClick()
        waitFor("model-search")
        node("model-search").performTextInput("claude")
        node("model-claude-opus-5").assertIsDisplayed().performClick()
        node("model-search").assertIsNotFocused()
        node("effort-high").performScrollTo().performClick()
        node("window-1000000")
            .performScrollTo()
            .assertIsDisplayed()
            .performClick()
            .assertIsSelected()
        node("model-apply").assertIsDisplayed().assertIsEnabled().performClick()
        waitFor("model-sheet", present = false)
        assertEquals(
            original?.copy(model = "claude-opus-5", effort = "high", contextWindow = 1000000),
            model.messageDraft(null).creation,
        )
        node("new-thread-model").performScrollTo().performClick()
        waitFor("model-reset")
        node("model-claude-opus-5").assertIsSelected()
        node("model-reset").assertIsDisplayed().performClick()
        assertEquals(original, model.messageDraft(null).creation)
        node("new-message-text").assertTextContains("Check the changes")
        assertNull(host.acted("set_model"))
        assertTrue(host.creations.isEmpty())
    }
}
