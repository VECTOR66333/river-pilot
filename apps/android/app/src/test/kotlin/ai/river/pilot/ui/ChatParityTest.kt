package ai.river.pilot.ui

import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.net.Uri
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.unit.dp
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class ChatParityTest : RiverPilotJourneyBase() {
    private val clipboard
        get() = RuntimeEnvironment.getApplication().getSystemService(ClipboardManager::class.java)

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun explainSendsOnlyTheShownQuestionAndPreservesBothDraftAndDismissal() {
        val followUp = "Which approach should ship? ".repeat(24)
        connect(followUpQuestion = followUp)
        val key = open(host.waitingThread)
        compose.onNodeWithTag("option-Roots").performClick()
        compose.onNodeWithTag("next").performClick()
        compose.onNodeWithTag("read-question").performScrollTo().performClick()
        val inSheet = hasAnyAncestor(hasTestTag("expanded-question"))
        val draft = "Keep this private until I submit"
        compose
            .onNode(hasTestTag("answer-text-q2") and inSheet)
            .performScrollTo()
            .performTextInput(draft)
        compose.onNode(hasTestTag("explain") and inSheet).performClick().assertIsNotEnabled()
        settled { host.sends.isNotEmpty() }
        val frame = host.sends.single()
        val action = frame.getValue("args").jsonObject.getValue("action").jsonObject
        assertEquals(key.host, text(frame, "host"))
        assertEquals(key.thread, text(action, "id"))
        assertEquals("queue", text(action, "delivery"))
        assertTrue(text(action, "prompt").contains(followUp))
        assertTrue(!text(action, "prompt").contains(draft))
        assertTrue(host.answers.isEmpty())
        compose.onNodeWithTag("close-question-sheet").performClick()
        compose.onNodeWithTag("explain").assertIsNotEnabled()
        compose.onNodeWithTag("dismiss").assertIsEnabled()
        compose.onNodeWithTag("answer-text-q2").assertTextContains(draft)
        compose.onNodeWithContentDescription("Question 1 of 2").performClick()
        compose.onNodeWithTag("option-Roots").assertIsSelected()
        compose.onNodeWithTag("explain").assertIsEnabled()
        host.publishOffline()
        settled { model.store.host(key.host)?.online != true }
        compose.onNodeWithTag("explain").assertIsNotEnabled()
    }

    @Test
    fun commandAcknowledgmentKeepsExplainDisabledBeforeTheChatEcho() {
        connect(commands = true)
        val key = open(host.waitingThread)
        compose.onNodeWithTag("explain").performClick()
        settled { host.sends.size == 1 && model.store.pending.value[key].isNullOrEmpty() }
        compose.onNodeWithTag("explain").assertIsNotEnabled()
        compose.runOnIdle { model.back() }
        open(host.waitingThread)
        compose.onNodeWithTag("explain").assertIsNotEnabled()
        assertEquals(1, host.sends.size)
    }

    @Test
    fun discardingAnExplanationLetsTheUserRequestItAgain() {
        connect()
        val key = open(host.waitingThread)
        compose.onNodeWithTag("explain").performClick().assertIsNotEnabled()
        settled { host.sends.size == 1 }
        compose.runOnIdle {
            val pending = model.store.pending.value.getValue(key).single()
            model.store.discardPending(key, pending.id)
        }
        compose.onNodeWithTag("explain").assertIsEnabled().performClick()
        settled { host.sends.size == 2 }
        assertTrue(host.answers.isEmpty())
    }

    @Test
    fun forceStopWithoutToolsIsStillSeparate() {
        connect()
        val key = open(host.runningThread)
        compose.onNodeWithContentDescription("Thread options").performClick()
        compose.onNodeWithTag("force-stop").performClick()
        compose.onNodeWithTag("kill-thread-and-tools").assertIsEnabled()
        compose.onNodeWithTag("kill-thread").performClick()
        assertEquals(key.thread, text(acted("kill_thread"), "id"))
        assertNull(host.acted("kill_thread_and_tools"))
    }

    @Test
    fun folderSearchFindsOlderExactNamesBeforeNewerPathMatches() {
        val recent =
            listOf("/a/web-admin", "/web/other") +
                List(15) { "/a/project$it" } +
                listOf("/b/web/", "C:\\dev\\Web")
        assertEquals(recent.take(12), recentFolderMatches(recent, ""))
        assertEquals(
            listOf("/b/web/", "C:\\dev\\Web", "/a/web-admin", "/web/other"),
            recentFolderMatches(recent, " WEB "),
        )
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun folderSearchSelectsTheOriginalPathForTheNewDraft() {
        connect()
        val path = model.store.host(host.id)!!.thread(host.waitingThread)!!.cwd
        compose.onNodeWithTag("new-message").performClick()
        settled { model.messageDraft(null).ready }
        compose.onNodeWithTag("new-thread-folder").performScrollTo().performClick()
        val search = compose.onNodeWithTag("recent-folder-search")
        search.performTextInput("not-a-real-folder")
        compose.onNodeWithText("No matching recent folders").assertIsDisplayed()
        search.performTextReplacement(path.substringAfterLast('/').uppercase())
        compose.onNodeWithText(path).performClick()
        assertEquals(path, model.messageDraft(null).creation?.cwd)
        assertTrue(host.creations.isEmpty())
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun wrappingAndFullScreenKeepTheOriginalCodeForCopy() {
        val line = "val answer = " + "1234567890".repeat(6)
        compose.setContent {
            RiverPilotTheme { MarkdownView("```kotlin\n$line\n```", Modifier.width(260.dp)) }
        }
        val code = compose.onNodeWithText(line)
        val height = code.getUnclippedBoundsInRoot().let { it.bottom - it.top }
        compose.onNodeWithText("Wrap").performClick()
        assertTrue(code.getUnclippedBoundsInRoot().let { it.bottom - it.top } > height)
        compose.onNodeWithText("Expand").performClick()
        val reader = hasAnyAncestor(hasTestTag("expanded-code"))
        compose.onNode(hasText(line) and reader).assertIsDisplayed()
        compose.onNode(hasText("Copy") and reader).performClick()
        assertEquals(line, clipboard.primaryClip?.getItemAt(0)?.text.toString())
        compose.onNode(hasText("Unwrap") and reader).performClick()
        compose.onNode(hasContentDescription("Close code") and reader).performClick()
        compose.onNodeWithTag("expanded-code").assertDoesNotExist()
        assertEquals(height, code.getUnclippedBoundsInRoot().let { it.bottom - it.top })
    }

    @Test
    fun clipboardChangesBeforePasteCannotTurnTextIntoAnAttachment() {
        connect()
        val key = open(host.runningThread)
        val uri = Uri.parse("content://test.paste/preview.png")
        clipboard.setPrimaryClip(ClipData("photo", arrayOf("image/png"), ClipData.Item(uri)))
        compose.onNodeWithTag("paste-image").assertDoesNotExist()
        compose.onNodeWithTag("attach").performClick()
        clipboard.setPrimaryClip(ClipData.newPlainText("text", uri.toString()))
        compose.onNodeWithTag("paste-image").performClick()
        compose.onNodeWithTag("attach-status").assertIsDisplayed()
        assertTrue(model.messageDraft(key).attachments.isEmpty())
        assertTrue(host.sends.isEmpty())
    }
}
