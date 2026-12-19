package ai.river.pilot.ui

import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.ThreadKey
import android.app.Application
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class ThreadParityJourneyTest : RiverPilotJourneyBase() {
    private fun menu(id: String) {
        compose
            .onNodeWithTag("thread-$id")
            .performScrollTo()
            .performSemanticsAction(SemanticsActions.OnLongClick)
    }

    private fun titleEdits(enabled: Boolean) {
        host.snapshotOverride = { _, base ->
            val caps =
                base.getValue("capabilities").jsonObject + ("titleEdits" to JsonPrimitive(enabled))
            JsonObject(base + ("capabilities" to JsonObject(caps)))
        }
        compose.runOnIdle { model.store.resync(host.id) }
        settled { model.store.host(host.id)?.snapshot?.capabilities?.titleEdits == enabled }
    }

    @Test
    fun rowsCountOnlyOpenRequestsAndAlertsAndAnnounceTheOwnersPullRequest() {
        connect()
        settled { model.dashboard.snapshots.value.containsKey(host.id) }
        fun state(id: String) =
            compose
                .onNodeWithTag("thread-$id")
                .fetchSemanticsNode()
                .config[SemanticsProperties.StateDescription]
        assertTrue(state(host.waitingThread).contains("Pull request 12, Ready to merge"))
        assertTrue(state(host.waitingThread).contains("1 waiting"))
        assertFalse(state(host.approvalThread).contains("Pull request"))
        assertTrue(state(host.approvalThread).contains("2 waiting"))
        compose
            .onNode(
                hasAnyAncestor(hasTestTag("thread-${host.approvalThread}")) and hasText("2"),
                useUnmergedTree = true,
            )
            .assertIsDisplayed()
        host.resolveRequest("ap1")
        host.resolveRequest("q1")
        settled { model.store.host(host.id)?.snapshot?.items?.none { it.isPendingRequest } == true }
        assertTrue(state(host.approvalThread).contains("1 waiting"))
        assertFalse(state(host.waitingThread).contains("waiting"))
        assertTrue(state(host.waitingThread).contains("Pull request 12"))

        val id = host.approvalThread
        val row = checkNotNull(model.store.host(host.id)?.thread(id))
        host.publishThread(
            id,
            Json.encodeToJsonElement(row.copy(placement = Placement.Retired)).jsonObject,
        )
        settled { model.store.host(host.id)?.thread(id)?.placement == Placement.Retired }
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithText("Retired").performScrollTo().performClick()
        waitFor("thread-$id")
        assertTrue(state(id).contains("1 waiting"))
    }

    @Test
    fun newestPRIsScopedByThreadOwnerNotDashboardSource() {
        connect()
        settled { model.dashboard.snapshots.value.containsKey(host.id) }
        val pr = model.dashboard.snapshots.value.getValue(host.id).prs.single()
        val newer =
            pr.copy(
                number = 14,
                threadHost = host.secondHost,
                lastCheckedAt = "2026-10-01T10:00:00Z",
            )
        val rows =
            listOf(HostedPR(host.id, newer), HostedPR(host.secondHost, pr), HostedPR(host.id, pr))
        val latest = latestThreadPRs(rows)
        assertEquals(newer, latest[ThreadKey(host.secondHost, pr.threadId)])
        assertEquals(pr, latest[ThreadKey(host.id, pr.threadId)])
    }

    @Test
    fun peekNonWaitingThreadDoesNotOpenItOrMarkItReadAndWorksOffline() {
        connect()
        val key = ThreadKey(host.id, host.runningThread)
        host.publishUnread(key.thread, true)
        settled { model.store.host(host.id)?.thread(key.thread)?.unread == true }
        menu(key.thread)
        compose.onNodeWithText("Rename…").assertDoesNotExist()
        compose.onNodeWithText("Peek latest").performClick()
        waitFor("thread-peek")
        settled { model.store.transcript(key).loaded }
        host.publishItem(key.thread, "preview", "assistant", "Latest update", 201)
        settled { model.store.transcript(key).items.any { it.id == "preview" } }
        compose.onNodeWithText("Latest update").assertIsDisplayed()
        compose.onNodeWithTag("peek-close").performClick()
        waitFor("thread-peek", present = false)
        assertNull(model.route)
        assertTrue(host.actions.isEmpty())
        assertTrue(model.store.host(host.id)?.thread(key.thread)?.unread == true)
        host.publishOffline()
        settled { model.store.host(host.id)?.online == false }
        menu(key.thread)
        compose.onNodeWithText("Mark as read").assertDoesNotExist()
        compose.onNodeWithText("Stop").assertDoesNotExist()
        compose.onNodeWithText("Peek latest").performClick()
        waitFor("thread-peek")
        compose.onNodeWithText("Latest update").assertIsDisplayed()
        compose.onNodeWithTag("peek-open-thread").performClick()
        settled { model.route == key }
    }

    @Test
    @Config(qualifiers = "w1000dp-h850dp")
    fun closingPeekDoesNotReleaseTheSplitDetailsTranscript() {
        connect()
        val key = open(host.runningThread)
        compose.runOnIdle { model.store.setWorkDetailAnchor(key, "work", "step") }
        menu(key.thread)
        compose.onNodeWithText("Peek latest").performClick()
        waitFor("thread-peek")
        compose.onNodeWithTag("peek-close").performClick()
        waitFor("thread-peek", present = false)
        assertEquals("step", model.store.workDetailAnchor(key, "work"))
        assertEquals(key, model.route)

        // Switching the detail to the previewed thread transfers retention to the chat.
        val next = ThreadKey(host.id, host.waitingThread)
        menu(next.thread)
        compose.onNodeWithText("Peek latest").performClick()
        waitFor("thread-peek")
        settled { model.store.transcript(next).loaded }
        open(next.thread)
        compose.runOnIdle { model.store.setWorkDetailAnchor(next, "work", "second step") }
        compose.onNodeWithTag("peek-close").performClick()
        waitFor("thread-peek", present = false)
        assertEquals("second step", model.store.workDetailAnchor(next, "work"))
        assertEquals(next, model.route)
    }

    @Test
    fun archiveSearchAndRestoreRemainAvailableAfterPeekAndCancelledRename() {
        connect()
        host.retiredTitle = "old" to "Archived project"
        titleEdits(true)
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithText("Retired").performScrollTo().performClick()
        waitFor("thread-old")
        compose.onNodeWithTag("archive-search").performTextInput("proj")
        val options = compose.onNodeWithContentDescription("Options for Archived project")
        options.performClick()
        compose.onNodeWithText("Peek latest").performClick()
        waitFor("thread-peek")
        settled { model.store.transcript(ThreadKey(host.id, "old")).loaded }
        compose.onNodeWithTag("peek-close").performClick()
        waitFor("thread-peek", present = false)
        options.performClick()
        compose.onNodeWithText("Rename…").performClick()
        compose.onNodeWithTag("rename-field").assertTextContains("Archived project")
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithTag("archive-search").assertTextContains("proj")
        compose.onNodeWithTag("restore-old").assertIsDisplayed()
        assertNull(model.route)
        assertTrue(host.actions.isEmpty())
    }

    @Test
    fun listAndChatPrefillAndSendOnlyChangedTrimmedTitles() {
        connect()
        titleEdits(true)
        menu(host.waitingThread)
        compose.onNodeWithText("Rename…").performClick()
        val field = compose.onNodeWithTag("rename-field")
        val save = compose.onNodeWithTag("rename-save")
        field.assertTextContains(host.waitingTitle)
        save.assertIsNotEnabled()
        field.performTextReplacement("   ")
        save.assertIsNotEnabled()
        field.performTextReplacement("  Review changes  ")
        save.performClick()
        val sent = acted("set_title")
        assertEquals(host.id, host.actionCalls.single { it.second == sent }.first)
        assertEquals(host.waitingThread, text(sent, "id"))
        assertEquals("Review changes", text(sent, "title"))
        waitFor("rename-field", present = false)
        assertNull(model.route)
        val key = open(host.runningThread)
        val title = checkNotNull(model.store.host(host.id)?.thread(key.thread)?.title)
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithText("Rename…").performClick()
        field.assertTextContains(title).performTextReplacement("New title")
        save.performClick()
        waitFor("rename-field", present = false)
        val chat = host.actions.filter { text(it, "action") == "set_title" }
        assertEquals(2, chat.size)
        assertEquals(key.thread, text(chat.last(), "id"))
        assertEquals("New title", text(chat.last(), "title"))
    }

    @Test
    fun losingSupportWhileEditingKeepsTheDraftButBlocksSaveAndHidesRename() {
        connect()
        titleEdits(true)
        menu(host.runningThread)
        compose.onNodeWithText("Rename…").performClick()
        compose.onNodeWithTag("rename-field").performTextReplacement("Keep this title")
        compose.onNodeWithTag("rename-save").assertIsEnabled()
        titleEdits(false)
        compose.onNodeWithTag("rename-save").assertIsNotEnabled()
        compose.onNodeWithTag("rename-field").assertTextContains("Keep this title")
        compose.onNodeWithText("Cancel").performClick()
        menu(host.runningThread)
        compose.onNodeWithText("Rename…").assertDoesNotExist()
        compose.onNodeWithText("Peek latest").performClick()
        waitFor("thread-peek")
        compose.onNodeWithTag("peek-open-thread").performClick()
        waitFor("thread-menu")
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithText("Show timestamps").assertIsDisplayed()
        compose.onNodeWithText("Rename…").assertDoesNotExist()
        assertNull(host.acted("set_title"))
    }

    @Test
    fun timestampsStillToggleForBothSidesOfTheConversation() {
        connect()
        val key = open(host.runningThread)
        val at = "2025-05-12T08:10:00Z"
        host.publishItem(key.thread, "out", "user", "Question", 101, at)
        host.publishItem(key.thread, "in", "assistant", "Reply", 102, at)
        waitFor("assistant-in")
        val incoming = compose.onNodeWithTag("age-in")
        incoming.assertDoesNotExist()
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithText("Rename…").assertDoesNotExist()
        compose.onNodeWithText("Show timestamps").performClick()
        val age =
            incoming
                .assertIsDisplayed()
                .fetchSemanticsNode()
                .config[SemanticsProperties.Text]
                .single()
                .text
        val outgoing =
            compose.onNode(
                hasAnyAncestor(hasTestTag("message-out")) and hasText(age),
                useUnmergedTree = true,
            )
        outgoing.assertIsDisplayed()
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithText("Hide timestamps").performClick()
        incoming.assertDoesNotExist()
        outgoing.assertDoesNotExist()
    }
}
