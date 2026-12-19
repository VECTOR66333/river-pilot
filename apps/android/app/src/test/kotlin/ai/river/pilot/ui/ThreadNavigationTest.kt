package ai.river.pilot.ui

import ai.river.pilot.kit.Answer
import ai.river.pilot.kit.Attachment
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemMessage
import ai.river.pilot.kit.ItemState
import ai.river.pilot.kit.Question
import ai.river.pilot.kit.TranscriptEntry
import ai.river.pilot.kit.TranscriptState
import android.app.Application
import android.icu.text.SearchIterator
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isDisplayed
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.height
import androidx.compose.ui.unit.width
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class ThreadNavigationTest {
    private fun message(
        id: String,
        text: String,
        kind: ItemKind = ItemKind.User,
        from: String? = null,
    ) =
        TranscriptEntry.Message(
            Item(
                id = id,
                threadId = "t",
                kind = kind,
                text = text,
                state = ItemState.Complete,
                from = from,
            )
        )

    @Test
    fun searchIsAccentInsensitiveAndRetainsSelectionAcrossUpdates() = runBlocking {
        val entries =
            listOf(
                message("a", "Voilà! VOILA!"),
                TranscriptEntry.Work("w", listOf("hidden"), false),
                message("b", "voila", ItemKind.Assistant),
                message("c", "Voila", ItemKind.Error),
                message("scheduled", "Voila"),
                message("docked", "Voila"),
            )
        val search = ThreadSearch("voila")
        val find = FindState()
        find.take(search.matches(NavigationSource(entries, setOf("docked"), setOf("scheduled"))))
        assertEquals(listOf("a", "b"), find.matches.rows.map { it.id })
        assertEquals("b", find.current?.id)
        find.step(1)
        assertEquals("a", find.current?.id)
        find.step(-1)
        assertEquals("b", find.current?.id)
        find.take(
            search.matches(
                NavigationSource(entries + message("later", "Voila"), emptySet(), emptySet())
            )
        )
        assertEquals("b", find.current?.id)
        find.take(
            search.matches(
                NavigationSource(listOf(message("b", "changed")), emptySet(), emptySet())
            )
        )
        find.step(1)
        assertNull(find.current)
    }

    @Test
    fun turnStopsUseOnlyOwnTurnsAndNeverPreviewRawAnswerPrompts() = runBlocking {
        val answer =
            message("answer", "agent prompt")
                .item
                .copy(
                    message =
                        ItemMessage(
                            "answer",
                            questions =
                                listOf(Question("id", "prompt", answer = Answer(text = "Option"))),
                        )
                )
        val entries =
            listOf(
                message("peer", "peer", from = "other"),
                message("agent", "response", ItemKind.Assistant),
                message("first", "\n  first line  \nsecond line"),
                message("queued", "queued"),
                TranscriptEntry.Message(answer),
                message("last", "😀".repeat(100)),
            )
        val stops = NavigationSource(entries, emptySet(), setOf("queued")).turns("Message", "File")
        assertEquals(listOf("first", "answer", "last"), stops.map { it.row.id })
        assertEquals(
            listOf("first line", "Option", "😀".repeat(90) + "…"),
            stops.map { it.preview },
        )
    }

    @Test
    fun matchesUseOriginalUnicodeOffsetsAndRejectZeroWidthHits() = runBlocking {
        fun ranges(query: String, text: String): List<IntRange> = buildList {
            val search = ThreadSearch(query).inText(text)
            var offset = search.first()
            while (offset != SearchIterator.DONE && search.matchLength > 0) {
                add(offset until offset + search.matchLength)
                offset = search.next()
            }
        }
        val text = "🥐 CAFÉ, Cafe\u0301 and café"
        assertEquals(
            listOf("CAFÉ", "Cafe\u0301", "café"),
            ranges("cafe", text).map { text.substring(it) },
        )
        assertEquals(listOf(0..1), ranges("🥐", text))
        assertEquals(listOf(1..2), ranges("東京", "在東京"))
        val source = NavigationSource(listOf(message("one", text)), emptySet(), emptySet())
        for (query in listOf("", " ", "\u0301")) assertTrue(
            ThreadSearch(query).matches(source).rows.isEmpty()
        )
    }

    @Test
    fun unchangedTailMembershipReusesResultsUntilThePrefixChanges() = runBlocking {
        val search = ThreadSearch("word")
        val prefix = Any()
        fun source(tail: String) =
            NavigationSource(
                listOf(message("first", "word"), message("reply", tail, ItemKind.Assistant)),
                emptySet(),
                emptySet(),
            )
        val first = search.matches(source("begin"), prefix)
        assertTrue(first === search.matches(source("beginning"), prefix))
        val both = search.matches(source("beginning word"), prefix)
        assertEquals(listOf("first", "reply"), both.rows.map { it.id })
        assertTrue(both === search.matches(source("beginning words"), prefix))
        assertEquals(first.rows, search.matches(source("revised"), prefix).rows)
    }

    @Test
    fun quotesHandleBlankLinesExistingSpacingAndTruncation() {
        val quote = "_From Assistant:_\n> one\n>\n> two\n\n"
        for (base in listOf("draft", "draft\n", "draft\n\n")) {
            assertEquals(
                "draft\n\n$quote",
                appendQuote(base, "  one\r\n\r\ntwo\n", "_From Assistant:_"),
            )
        }
        assertEquals("draft", appendQuote("draft", "  ", ""))
        assertEquals("> " + "a".repeat(1200) + "…\n\n", appendQuote(" ", "a".repeat(1250), ""))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ThreadNavigationJourneyTest : RiverPilotJourneyBase() {
    @Test
    fun findRevealsLoadedHistoryAndMarksRenderedWords() {
        connect()
        val key = open(host.runningThread)
        host.publishItem(key.thread, "first", "assistant", "**Café** café", 1)
        for (seq in 2..110) host.publishItem(
            key.thread,
            "item-$seq",
            "assistant",
            "Other $seq",
            seq,
        )
        host.publishItem(key.thread, "last", "user", "Last CAFE", 111)
        settled { model.store.transcript(key).items.lastOrNull()?.id == "last" }
        assertTrue(model.store.transcript(key).hidesEarlier)
        compose.onNodeWithTag("find-in-thread").performClick()
        val field = compose.onNodeWithTag("find-field")
        field.assertIsFocused().performTextInput(" cafe ")
        waitFor("find-count")
        compose.onNodeWithTag("find-count").assertTextEquals("2 of 2")
        field.performImeAction()
        waitFor("assistant-first")
        compose.onNodeWithTag("find-count").assertTextEquals("1 of 2")
        compose.onNodeWithTag("find-match").assertIsDisplayed()
        settled("marks on both words") {
            val node = compose.onAllNodesWithText("Café café").fetchSemanticsNodes().singleOrNull()
            node
                ?.config
                ?.get(SemanticsProperties.Text)
                ?.single()
                ?.spanStyles
                ?.filter { it.item.background != Color.Unspecified }
                ?.map { it.start until it.end } == listOf(0..3, 5..8)
        }
        host.publishItem(key.thread, "later", "assistant", "Another cafe", 112)
        settled { compose.onAllNodesWithText("1 of 3").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("assistant-first").assertIsDisplayed()
        compose.onNodeWithTag("find-previous").performClick()
        waitFor("assistant-later")
        compose.onNodeWithTag("find-next").performClick()
        waitFor("assistant-first")
        field.performTextReplacement("not in the transcript")
        waitFor("find-count")
        compose.onNodeWithTag("find-count").assertTextEquals("No matches")
        compose.onNodeWithTag("find-next").assertIsNotEnabled()
        compose.onNodeWithTag("find-done").performClick()
        field.assertDoesNotExist()
        compose.onNodeWithTag("find-match").assertDoesNotExist()
    }

    @Test
    fun findBringsMatchingCodeInsideALongReplyIntoView() {
        connect()
        val key = open(host.runningThread)
        val text = "Before\n\n".repeat(50) + "```\nMarker\n```\n\n" + "After\n\n".repeat(50)
        host.publishItem(key.thread, "long", "assistant", text, 1)
        waitFor("assistant-long")
        compose.onNodeWithTag("find-in-thread").performClick()
        compose.onNodeWithTag("find-field").performTextInput("marker")
        waitFor("find-match")
        val marker = compose.onNodeWithText("Marker")
        settled("matching code is marked") {
            marker
                .fetchSemanticsNode()
                .config[SemanticsProperties.Text]
                .single()
                .spanStyles
                .isNotEmpty()
        }
        compose.waitForIdle()
        marker.assertIsDisplayed()
    }

    @Test
    fun accessibleQuoteAppendsAndLeavesCaretAtEndWithoutSending() {
        connect()
        val key = open(host.runningThread)
        val file = Attachment("a.txt", "a.txt", "text/plain")
        compose.runOnIdle { model.messageDraft(key).replace("My draft", listOf(file)) }
        host.publishItem(key.thread, "reply", "assistant", "Answer **here**", 1)
        waitFor("assistant-reply")
        val actions =
            compose
                .onNodeWithTag("message-reply")
                .fetchSemanticsNode()
                .config[SemanticsActions.CustomActions]
        compose.runOnIdle { assertTrue(actions.single { it.label == "Quote in chat" }.action()) }
        compose.onNodeWithTag("composer").assertIsFocused().performTextInput("Reply")
        val draft = model.messageDraft(key)
        assertEquals("My draft\n\n_From Assistant:_\n> Answer **here**\n\nReply", draft.text)
        assertEquals(listOf(file), draft.attachments)
        assertTrue(host.sends.isEmpty())
    }

    @Test
    fun scrubberJumpsToFirstAndLastTurnByTouchAndAccessibility() {
        connect()
        val key = open(host.runningThread)
        host.publishItem(key.thread, "oldest", "user", "My oldest turn", 1)
        for (seq in 2..110) host.publishItem(
            key.thread,
            "item-$seq",
            "assistant",
            "Other $seq",
            seq,
        )
        host.publishItem(key.thread, "newest", "user", "My newest turn", 111)
        settled { model.store.transcript(key).items.lastOrNull()?.id == "newest" }
        waitFor("turn-scrubber")
        val scrubber = compose.onNodeWithTag("turn-scrubber")
        scrubber.performTouchInput { down(Offset(center.x, 1f)) }
        compose.onNodeWithTag("turn-scrubber-preview").assertIsDisplayed()
        scrubber.performTouchInput { up() }
        compose.onNodeWithTag("turn-scrubber-preview").assertDoesNotExist()
        settled { compose.onAllNodesWithText("My oldest turn").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("My oldest turn").assertIsDisplayed()
        compose.onNodeWithTag("jump-to-latest").assertIsDisplayed()
        scrubber.performSemanticsAction(SemanticsActions.SetProgress) { it(1f) }
        compose.onNodeWithText("My newest turn").assertIsDisplayed()
        scrubber.performSemanticsAction(SemanticsActions.RequestFocus)
        scrubber.performKeyInput { pressKey(Key.DirectionUp) }
        compose.onNodeWithText("My oldest turn").assertIsDisplayed()
    }

    @Test
    fun tailTokensKeepTheNavigationIndexButRevisionsToOlderRowsInvalidateIt() {
        val cache = TranscriptDerivedCache()
        val prefix =
            (1..300).map {
                Item(
                    "$it",
                    threadId = "t",
                    kind = ItemKind.User,
                    text = "$it",
                    state = ItemState.Complete,
                )
            }
        val tail =
            Item(
                "reply",
                threadId = "t",
                kind = ItemKind.Assistant,
                text = "Starting",
                state = ItemState.Running,
            )
        fun revision(items: List<Item>): Int {
            cache.updateDerived(
                items,
                items.map { TranscriptEntry.Message(it) },
                emptySet(),
                emptySet(),
                true,
            )
            return cache.navigationRevision
        }
        val first = revision(prefix + tail)
        repeat(30) { assertEquals(first, revision(prefix + tail.copy(text = "Step $it"))) }
        assertTrue(
            first < revision(listOf(prefix.first().copy(text = "updated")) + prefix.drop(1) + tail)
        )
    }

    private fun earlierAndRecentHistory() {
        val last = TranscriptState.WINDOW + 10
        host.transcriptPages = { args ->
            val recent = args["before"] == null
            val items = if (recent) 2..last else 1..1
            buildJsonObject {
                put("threadId", host.runningThread)
                put(
                    "items",
                    JsonArray(
                        items.map { seq ->
                            buildJsonObject {
                                put("id", "nav-$seq")
                                put("threadId", host.runningThread)
                                put("seq", seq)
                                put("kind", if (seq == 3 || seq == 52) "user" else "assistant")
                                put("display", "reply")
                                put("state", "complete")
                                put(
                                    "text",
                                    when (seq) {
                                        1 -> "Before the window"
                                        2 -> "**Café** was here. CAFE again."
                                        last -> "```\nLatest café\n```"
                                        else -> "Conversation row $seq"
                                    },
                                )
                            }
                        }
                    ),
                )
                if (recent) put("before", 2)
            }
        }
    }

    private fun waitForMarkedText(text: String, count: Int) {
        val marked = hasText(text) and hasAnyAncestor(hasTestTag("find-match"))
        settled("expected $count marks on $text") {
            val node =
                compose
                    .onAllNodes(marked, useUnmergedTree = true)
                    .fetchSemanticsNodes()
                    .singleOrNull()
            node?.config?.getOrNull(SemanticsProperties.Text)?.singleOrNull()?.spanStyles?.count {
                it.item.background != Color.Unspecified
            } == count
        }
        compose.onNode(marked, useUnmergedTree = true).assertIsDisplayed()
    }

    @Test
    fun matchingTextArrivingInTheSameReplyRevealsTheMatchingBlock() {
        connect()
        val key = open(host.runningThread)
        val reply =
            Item(
                "long-reply",
                seq = 500,
                threadId = key.thread,
                kind = ItemKind.Assistant,
                display = "reply",
                state = ItemState.Running,
                text = "Opening paragraph. ".repeat(300),
            )
        host.publishToolHeader(reply)
        settled { model.store.transcript(key).items.lastOrNull()?.id == reply.id }
        compose.onNodeWithTag("find-in-thread").performClick()
        compose.onNodeWithTag("find-field").performTextInput("zebras")
        settled { compose.onAllNodes(hasText("No matches")).fetchSemanticsNodes().isNotEmpty() }
        host.publishToolHeader(
            reply.copy(
                text =
                    reply.text + "\n\nZebras in the middle\n\n" + "Closing paragraph. ".repeat(300)
            )
        )
        waitFor("find-match")
        settled("matching block in a long reply is visible") {
            compose.onNodeWithText("Zebras in the middle").isDisplayed()
        }
        waitForMarkedText("Zebras in the middle", 1)
        compose.onNodeWithTag("find-next").assertIsNotEnabled()
    }

    @Test
    @Config(qualifiers = "w320dp-h420dp")
    fun findFieldAndControlsRemainReachableWithLargeTextAndNoResults() {
        connect()
        compose.runOnIdle { fontScale.floatValue = 2f }
        open(host.runningThread)
        compose.onNodeWithTag("find-in-thread").assertIsDisplayed().performClick()
        val field = compose.onNodeWithTag("find-field")
        field.performTextInput("no result for this query")
        settled { compose.onAllNodes(hasText("No matches")).fetchSemanticsNodes().isNotEmpty() }
        field.assertIsDisplayed().performTextReplacement("again")
        compose.onNodeWithTag("find-previous").assertIsDisplayed()
        compose.onNodeWithTag("find-next").assertIsDisplayed()
        compose.onNodeWithTag("find-done").assertIsDisplayed().performClick()
        field.assertDoesNotExist()
    }

    @Test
    fun documentsOpenForTheThreadWithoutChangingTheSelectedTab() {
        connect()
        val key = open(host.runningThread)
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithTag("menu-documents").performClick()
        waitFor("docs-grid")
        compose.onNodeWithTag("docs-briefs").performClick()
        waitFor("brief-summary")
        compose.onNodeWithTag("brief-summary").performClick()
        waitFor("brief-detail")
        compose.onNodeWithTag("doc-back").performClick()
        waitFor("brief-summary")
        backOnTheSheet()
        waitFor("docs-grid", false)
        assertEquals(key, model.route)
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithTag("menu-documents").performClick()
        waitFor("docs-grid")
        val close = compose.onNodeWithTag("close-thread-documents")
        val bounds = close.assertIsDisplayed().getBoundsInRoot()
        assertTrue(bounds.width >= 48.dp && bounds.height >= 48.dp)
        close.performClick()
        waitFor("docs-grid", false)
        assertEquals(key, model.route)
    }

    @Test
    fun scrubberSupportsTouchAndAccessibleStepsAndHistoryMenuLoadsOnePage() {
        connect()
        earlierAndRecentHistory()
        val key = open(host.runningThread)
        resynced(key)
        waitFor("turn-scrubber")
        val scrubber = compose.onNodeWithTag("turn-scrubber")
        scrubber.performTouchInput { click(topCenter) }
        settled {
            compose.onAllNodes(hasText("Conversation row 3")).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText("Conversation row 3").assertIsDisplayed()
        scrubber.performSemanticsAction(SemanticsActions.SetProgress) { assertTrue(it(1f)) }
        compose.onNodeWithText("Conversation row 52").assertIsDisplayed()
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithTag("menu-load-earlier").performClick()
        settled { !model.store.transcript(key).hidesEarlier }
        compose.onNodeWithTag("thread-menu").performClick()
        compose.onNodeWithTag("menu-load-earlier").performClick()
        settled { model.store.transcript(key).before == null }
        assertEquals("nav-1", model.store.transcript(key).entries.first().id)
        compose.onNodeWithText("Conversation row 52").assertIsDisplayed()
    }
}
