package ai.river.pilot.ui

import android.app.Application
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertHasNoClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.click
import androidx.compose.ui.test.hasProgressBarRangeInfo
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], application = Application::class, qualifiers = "w360dp")
class BriefBodyTest {
    @get:Rule val compose = createComposeRule()

    private var html by mutableStateOf<String?>(null)
    private var markdown by mutableStateOf<String?>(null)
    private val opened = mutableListOf<String>()

    private fun show(rich: String?, plain: String? = null) {
        html = rich
        markdown = plain
        val handler =
            object : UriHandler {
                override fun openUri(uri: String) {
                    opened.add(uri)
                }
            }
        compose.setContent {
            RiverPilotTheme {
                CompositionLocalProvider(
                    LocalMarkdownLinks provides MarkdownLinks(openThread = { opened.add(it) }),
                    LocalUriHandler provides handler,
                ) {
                    Column(Modifier.verticalScroll(rememberScrollState())) {
                        BriefBody(html, markdown)
                    }
                }
            }
        }
    }

    private fun awaitText(text: String) {
        compose.waitUntil(10_000) {
            compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty()
        }
    }

    private fun node(text: String) = compose.onNodeWithText(text).fetchSemanticsNode()

    @Test
    fun nativeRichLayoutKeepsHeadingEmphasisComparisonBarsAndAlignedCells() {
        show(
            """
            <!DOCTYPE html><html><head><style>body {color: transparent}</style></head><body>
            <h1>A &amp; B</h1><p>One <strong>bold <em>choice</em></strong>.</p>
            <div><div><h2>East</h2><div>30%</div><div><span style="width:30%"></span></div></div>
            <div><h2>West</h2><div>90%</div><div><span style="width: 90%;"></span></div></div></div>
            <table><thead><tr><th>Route</th><th>Risk</th></tr></thead>
            <tbody><tr><td>North over the mountain pass</td><td>Low</td></tr>
            <tr><td>South</td><td>High</td></tr></tbody></table></body></html>
            """
                .trimIndent()
        )
        awaitText("A & B")
        assertTrue(node("A & B").config.contains(SemanticsProperties.Heading))
        val line = node("One bold choice.").config[SemanticsProperties.Text].single()
        assertTrue(line.spanStyles.any { it.item.fontWeight == FontWeight.Bold })
        assertTrue(line.spanStyles.any { it.item.fontStyle == FontStyle.Italic })
        assertTrue(node("East").boundsInRoot.left < node("West").boundsInRoot.left)
        for (value in listOf(0.3f, 0.9f)) {
            compose
                .onNode(hasProgressBarRangeInfo(ProgressBarRangeInfo(value, 0f..1f)))
                .assertIsDisplayed()
        }
        assertEquals(node("Risk").boundsInRoot.left, node("Low").boundsInRoot.left)
        assertEquals(node("South").boundsInRoot.top, node("High").boundsInRoot.top)
        compose.onNodeWithText("Rich").assertDoesNotExist()
    }

    @Test
    fun comparisonHighlightsLeadValuesButKeepsTheExplanationsAndTableReadable() {
        show(
            """
            <section><div><h2>East</h2><div>12.1 min</div><p>Distance 13</p></div>
            <div><h2>West</h2><p>2.4 min</p><p>Distance 7</p></div></section>
            <table><tr><th>Distance</th><th>Time</th></tr><tr><td>13</td><td>12.1</td></tr></table>
            """
                .trimIndent()
        )
        awaitText("East")
        fun style(label: String) =
            mutableListOf<TextLayoutResult>()
                .also {
                    node(label).config[SemanticsActions.GetTextLayoutResult].action!!.invoke(it)
                }
                .single()
                .layoutInput
                .style
        val body = style("Distance 13")
        for (value in listOf("12.1 min", "2.4 min")) {
            assertTrue(style(value).fontSize > body.fontSize)
            assertEquals(FontWeight.Bold, style(value).fontWeight)
            assertEquals("tnum", style(value).fontFeatureSettings)
        }
        assertEquals(body.fontSize, style("12.1").fontSize)
        assertEquals("tnum", style("12.1").fontFeatureSettings)
        assertEquals(node("Time").boundsInRoot.left, node("12.1").boundsInRoot.left)
    }

    @Test
    @Config(qualifiers = "w260dp")
    fun narrowComparisonsStackInReadingOrder() {
        show("<div><div><h2>One</h2><p>135</p></div><div><h2>Two</h2><p>240</p></div></div>")
        awaitText("One")
        assertTrue(node("135").boundsInRoot.bottom <= node("Two").boundsInRoot.top)
        assertEquals(node("135").boundsInRoot.left, node("240").boundsInRoot.left)
    }

    @Test
    fun switchShowsOnlyOneRepresentationAndResetsForAnotherBrief() {
        show("<p>First</p>", "**Alternate**")
        awaitText("First")
        compose.onNodeWithText("Rich").assertIsSelected()
        compose.onNodeWithText("Alternate").assertDoesNotExist()
        compose.onNodeWithText("Markdown").performClick().assertIsSelected()
        compose.onNodeWithText("Alternate").assertIsDisplayed()
        compose.onNodeWithText("First").assertDoesNotExist()
        compose.onNodeWithText("Rich").performClick().assertIsSelected()
        compose.onNodeWithText("First").assertIsDisplayed()
        compose.onNodeWithText("Markdown").performClick()
        html = "<h2>Second</h2>"
        awaitText("Second")
        compose.onNodeWithText("Rich").assertIsSelected()
        compose.onNodeWithText("Alternate").assertDoesNotExist()
    }

    @Test
    fun emptyUnsupportedOrOverlyNestedRichContentFallsBackWithoutAToggle() {
        show("<script>hidden()</script><img src='content://example/picture'>", "**Usable**")
        awaitText("Usable")
        compose.onNodeWithText("Markdown").assertDoesNotExist()
        html = "<table><tr><td></td></tr></table>"
        markdown = "**No data**"
        awaitText("No data")
        compose.onNodeWithText("Rich").assertDoesNotExist()
        html = "<div>".repeat(1000) + "nested" + "</div>".repeat(1000)
        markdown = "## Bounded"
        awaitText("Bounded")
        compose.onNodeWithText("Rich").assertDoesNotExist()
        html = "<p title='unfinished>"
        markdown = "## Readable"
        awaitText("Readable")
        compose.onNodeWithText("Rich").assertDoesNotExist()
        markdown = "  "
        val fallback = "Open this brief on your computer to read its contents."
        awaitText(fallback)
        compose.onNodeWithText("Readable").assertDoesNotExist()
        html = null
        compose.onNodeWithText(fallback).assertDoesNotExist()
    }

    @Test
    fun preservesQuestionCopyAndListWithoutRenderingPayloadOrInventingControls() {
        show(
            """
            <section data-rp-questions>
              <p>Compare &#x3c; 5<br> Pick &#49;</p>
              <ol><li><em>East</em></li><li>West</li></ol>
              <script type="application/json">{"id":"private-id", "questions":[]}</script>
            </section>
            """
                .trimIndent()
        )
        awaitText("Compare < 5\nPick 1")
        compose.onNodeWithText("1.").assertIsDisplayed()
        compose.onNodeWithText("2.").assertIsDisplayed()
        compose.onNodeWithText("East").assertHasNoClickAction()
        compose.onNodeWithText("West").assertHasNoClickAction()
        compose.onNodeWithText("private-id", substring = true).assertDoesNotExist()
    }

    @Test
    fun activeMarkupIsOmittedAndDestinationsNeverBecomeActions() {
        show(
            """
            <meta http-equiv="refresh" content="0; url=https://example.invalid">
            <SCRIPT>hidden()</SCRIPT><style>hidden</style><!-- hidden -->
            <form action='content://hidden'><button>hidden</button><input value='hidden'></form>
            <iframe src='file:///hidden'>hidden</iframe><video src='https://example.invalid'>hidden</video>
            <svg><text>hidden</text></svg><img src='content://hidden' onerror='hidden()'>
            <p onclick='hidden()'><a href='intent://hidden'>Label</a> &lt;script&gt;</p>
            <p><a href='https://example.invalid'>Public</a></p>
            <p><a href='thread:other'>Thread</a></p>
            """
                .trimIndent(),
            "[Web](https://example.invalid)\n\n[Owner](thread:other)",
        )
        awaitText("Label <script>")
        compose.onNodeWithText("hidden", substring = true).assertDoesNotExist()
        for (label in listOf("Label <script>", "Public", "Thread")) {
            compose.onNodeWithText(label).assertHasNoClickAction()
            val text = node(label).config[SemanticsProperties.Text].single()
            assertTrue(text.getLinkAnnotations(0, text.length).isEmpty())
        }
        compose.onNodeWithText("Markdown").performClick()
        compose.onNodeWithText("Web").performTouchInput { click() }
        compose.onNodeWithText("Owner").performTouchInput { click() }
        compose.waitForIdle()
        assertTrue(opened.isEmpty())
    }

    @Test
    fun standaloneMarkdownStillUsesTheExistingThreadAndUriHandlers() {
        show("  ", "[Web](https://example.invalid)\n\n[Owner](thread:other)")
        compose.onNodeWithText("Markdown").assertDoesNotExist()
        compose.onNodeWithText("Web").performTouchInput { click() }
        compose.onNodeWithText("Owner").performTouchInput { click() }
        compose.waitForIdle()
        assertEquals(listOf("https://example.invalid", "other"), opened)
    }
}
