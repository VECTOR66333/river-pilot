package ai.river.pilot.ui

import ai.river.pilot.R
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun BriefBody(html: String?, markdown: String?) {
    val body = markdown?.takeIf { it.isNotBlank() }
    val source = html?.takeIf { it.isNotBlank() }
    val blocks =
        if (source == null) RichBrief(null)
        else
            key(source) {
                val parsed by
                    produceState<RichBrief?>(null) {
                        value = withContext(Dispatchers.Default) { RichBrief(source) }
                    }
                parsed
            }
    if (blocks == null) {
        LinearProgressIndicator(Modifier.fillMaxWidth())
        return
    }
    blocks.Content(body)
}

/** Parse once, outside composition, and share the same native reader for both formats. */
internal class RichBrief(private val source: String?) {
    private val blocks = source?.let { BriefReader(it).read() }.orEmpty()

    @Composable
    fun Content(body: String?, preferMarkdown: Boolean = false) {
        if (blocks.isEmpty() && body == null) {
            if (source != null) Caption(stringResource(R.string.brief_body_unavailable))
            return
        }
        var showRich by
            rememberSaveable(source, body) {
                mutableStateOf(blocks.isNotEmpty() && (body == null || !preferMarkdown))
            }
        HorizontalDivider(
            Modifier.testTag(if (showRich) "brief-rich" else "brief-text"),
            color = RiverPilotPalette.border,
        )
        if (blocks.isNotEmpty() && body != null) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(
                    selected = showRich,
                    onClick = { showRich = true },
                    label = { Text(stringResource(R.string.brief_body_rich)) },
                )
                FilterChip(
                    selected = !showRich,
                    onClick = { showRich = false },
                    label = { Text(stringResource(R.string.brief_body_markdown)) },
                )
            }
        }
        if (showRich) {
            SelectionContainer { RichBlocks(blocks) }
        } else if (body != null) {
            // Preserve thread links for ordinary Markdown briefs. A rich brief's alternate text
            // must not inherit the owning thread's picture loader or navigation callbacks.
            val content: @Composable () -> Unit = { SelectionContainer { MarkdownView(body) } }
            if (source == null) content()
            else
                CompositionLocalProvider(
                    LocalMarkdownLinks provides MarkdownLinks(),
                    LocalUriHandler provides NoNavigation,
                    content = content,
                )
        }
    }
}

private object NoNavigation : UriHandler {
    override fun openUri(uri: String) = Unit
}

private class BriefBlock(
    val tag: String,
    val text: AnnotatedString? = null,
    val fraction: Float? = null,
) {
    val children = mutableListOf<BriefBlock>()

    fun hasContent(): Boolean = text != null || fraction != null || children.any { it.hasContent() }

    // A malformed or exceptionally wide table still reads in document order without creating
    // a layout wider than Compose can measure.
    fun isTable(): Boolean =
        tag == "table" &&
            children.all { row ->
                row.tag == "tr" &&
                    row.children.size in 1..32 &&
                    row.children.all { it.tag == "td" || it.tag == "th" }
            }
}

// The input is never a page: only text, fixed styles and numeric bar widths reach Compose.
// Bound both parsing and the size of the eager layout in the document's scrolling column.
private class BriefReader(private val source: String) {
    private val root = BriefBlock("body")
    private val parents = mutableListOf(root)
    private val styles = mutableListOf<Pair<String, SpanStyle>>()
    private var line = AnnotatedString.Builder()
    private var space = false
    private var lineStart = 0

    fun read(): List<BriefBlock> {
        if (source.length > 512 * 1024) return emptyList()
        var cursor = 0
        var count = 0
        while (cursor < source.length) {
            if (++count > 4096 || parents.size > 24 || styles.size > 24) return emptyList()
            val start = source.indexOf('<', cursor).let { if (it == -1) source.length else it }
            append(source.substring(cursor, start))
            if (start == source.length) break
            if (source.startsWith("<!--", start)) {
                val end = source.indexOf("-->", start + 4)
                if (end == -1) return emptyList()
                cursor = end + 3
                continue
            }
            val match = tagPattern.matchAt(source, start) ?: return emptyList()
            cursor = match.range.last + 1
            val (slash, name, attributes) = match.destructured
            val tag = name.lowercase()
            val closing = slash.isNotEmpty()
            when {
                tag in omitted -> {
                    if (!closing && !attributes.endsWith('/')) {
                        val end = source.indexOf("</$tag", cursor, ignoreCase = true)
                        if (end == -1) return emptyList()
                        cursor = end
                    }
                }
                tag == "br" -> {
                    space = false
                    line.append('\n')
                    lineStart = line.length
                }
                tag == "span" &&
                    !closing &&
                    source.startsWith("</span>", cursor, ignoreCase = true) -> {
                    val width =
                        barWidth.matchEntire(attributes)?.groupValues?.get(1)?.toFloatOrNull()
                    if (width != null && width in 0f..100f) {
                        flush()
                        parents.last().children.add(BriefBlock("bar", fraction = width / 100f))
                    }
                }
                tag in inlineStyles -> {
                    if (closing) {
                        val index = styles.indexOfLast { it.first == tag }
                        if (index >= 0) styles.removeAt(index)
                    } else styles.add(tag to inlineStyles.getValue(tag))
                }
                tag in containers -> {
                    flush()
                    if (closing) {
                        val index = parents.indexOfLast { it.tag == tag }
                        if (index > 0) while (parents.size > index) close()
                    } else if (!attributes.endsWith('/')) parents.add(BriefBlock(tag))
                }
            }
        }
        flush()
        while (parents.size > 1) close()
        return root.children.takeIf { it.any(BriefBlock::hasContent) }.orEmpty()
    }

    private fun close() {
        val block = parents.removeAt(parents.lastIndex)
        if (block.children.isNotEmpty() || block.tag == "td" || block.tag == "th") {
            parents.last().children.add(block)
        }
    }

    private fun append(raw: String) {
        if (raw.isEmpty()) return
        val text =
            entity.replace(raw) { match ->
                val name = match.groupValues[1]
                val code =
                    when {
                        name.startsWith("#x", ignoreCase = true) -> name.drop(2).toIntOrNull(16)
                        name.startsWith('#') -> name.drop(1).toIntOrNull()
                        else -> null
                    }
                if (code != null && Character.isValidCodePoint(code))
                    String(Character.toChars(code))
                else entities[name] ?: match.value
            }
        val start = line.length
        val preserve = parents.last().tag == "pre"
        for (char in text) {
            if (!preserve && char.isWhitespace()) {
                space = line.length > lineStart
            } else {
                if (space) line.append(' ')
                space = false
                line.append(char)
            }
        }
        if (line.length > start && styles.isNotEmpty()) {
            val style = styles.fold(SpanStyle()) { result, entry -> result.merge(entry.second) }
            line.addStyle(style, start, line.length)
        }
    }

    private fun flush() {
        if (line.length > 0) {
            val text = line.toAnnotatedString()
            if (text.isNotBlank()) parents.last().children.add(BriefBlock("text", text))
            line = AnnotatedString.Builder()
            lineStart = 0
        }
        space = false
    }

    companion object {
        private val tagPattern =
            Regex("""<(/?)(!?[a-zA-Z][\w:-]*+)((?:[^<>"']++|"[^"]*"|'[^']*')*+)>""")
        private val barWidth =
            Regex(
                """\s*style\s*=\s*["']\s*width\s*:\s*(\d{1,3}(?:\.\d+)?)%\s*;?\s*["']\s*""",
                RegexOption.IGNORE_CASE,
            )
        private val entity = Regex("""&(#?[a-zA-Z0-9]{1,16});""")
        private val entities =
            mapOf(
                "lt" to "<",
                "gt" to ">",
                "amp" to "&",
                "quot" to "\"",
                "apos" to "'",
                "nbsp" to "\u00a0",
                "mdash" to "—",
                "ndash" to "–",
                "middot" to "·",
            )
        private val omitted =
            setOf(
                "head",
                "title",
                "script",
                "style",
                "template",
                "form",
                "button",
                "select",
                "textarea",
                "iframe",
                "object",
                "audio",
                "video",
                "svg",
                "canvas",
                "math",
            )
        private val containers =
            setOf(
                "div",
                "section",
                "article",
                "aside",
                "p",
                "h1",
                "h2",
                "h3",
                "h4",
                "h5",
                "h6",
                "blockquote",
                "pre",
                "ul",
                "ol",
                "li",
                "table",
                "tr",
                "td",
                "th",
            )
        private val inlineStyles =
            mapOf(
                "b" to SpanStyle(fontWeight = FontWeight.Bold),
                "strong" to SpanStyle(fontWeight = FontWeight.Bold),
                "i" to SpanStyle(fontStyle = FontStyle.Italic),
                "em" to SpanStyle(fontStyle = FontStyle.Italic),
                "u" to SpanStyle(textDecoration = TextDecoration.Underline),
                "code" to SpanStyle(fontFamily = FontFamily.Monospace),
            )
    }
}

@Composable
private fun RichBlocks(
    blocks: List<BriefBlock>,
    modifier: Modifier = Modifier,
    role: String = "body",
) {
    val typography = MaterialTheme.typography
    val heading = role.startsWith('h')
    val style =
        when (role) {
            "h1" -> typography.titleLarge
            "h2" -> typography.titleMedium
            "pre" -> typography.bodySmall.copy(fontFamily = FontFamily.Monospace)
            "td",
            "th" -> typography.bodyMedium.copy(fontFeatureSettings = "tnum")
            else -> if (heading) typography.titleSmall else typography.bodyMedium
        }
    val card =
        Modifier.background(RiverPilotPalette.inset, RoundedCornerShape(12.dp)).padding(12.dp)
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for ((index, block) in blocks.withIndex()) {
            val children = block.children
            // Emphasize the lead value in paired cards, not every number in the explanation.
            val value =
                if (
                    role == "comparison" &&
                        blocks.getOrNull(index - 1)?.tag?.startsWith('h') == true
                )
                    block.text ?: children.singleOrNull()?.text
                else null
            when {
                value != null &&
                    value.any(Char::isDigit) &&
                    block.tag in listOf("text", "div", "p") ->
                    Text(
                        value,
                        style = typography.headlineMedium.copy(fontFeatureSettings = "tnum"),
                        fontWeight = FontWeight.Bold,
                    )
                block.text != null ->
                    Text(
                        block.text,
                        if (heading) Modifier.semantics { heading() } else Modifier,
                        style = style,
                        fontWeight = if (heading || role == "th") FontWeight.Bold else null,
                    )
                block.fraction != null ->
                    LinearProgressIndicator(
                        progress = { block.fraction },
                        modifier = Modifier.fillMaxWidth(),
                    )
                block.isTable() -> RichTable(children)
                block.tag == "li" ->
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(if (role == "ol") "${index + 1}." else "•")
                        RichBlocks(children)
                    }
                children.size == 2 &&
                    children.all { child ->
                        child.tag == "div" && child.children.any { it.tag.startsWith('h') }
                    } -> {
                    BoxWithConstraints(Modifier.fillMaxWidth()) {
                        if (maxWidth < 288.dp * LocalDensity.current.fontScale) {
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                for (child in children) RichBlocks(
                                    child.children,
                                    Modifier.fillMaxWidth().then(card),
                                    "comparison",
                                )
                            }
                        } else {
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                for (child in children) RichBlocks(
                                    child.children,
                                    Modifier.weight(1f).then(card),
                                    "comparison",
                                )
                            }
                        }
                    }
                }
                else ->
                    RichBlocks(
                        children,
                        when (block.tag) {
                            "blockquote",
                            "aside",
                            "pre" -> card
                            else -> Modifier
                        },
                        block.tag,
                    )
            }
        }
    }
}

@Composable
private fun RichTable(rows: List<BriefBlock>) {
    val columns = rows.maxOf { it.children.size }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val width = maxOf(maxWidth, 108.dp * LocalDensity.current.fontScale * columns)
        Column(Modifier.horizontalScroll(rememberScrollState())) {
            for (row in rows) {
                Row(Modifier.width(width)) {
                    for (cell in row.children) {
                        RichBlocks(
                            cell.children,
                            Modifier.width(width / columns)
                                .padding(horizontal = 6.dp, vertical = 8.dp),
                            cell.tag,
                        )
                    }
                }
                HorizontalDivider(color = RiverPilotPalette.border)
            }
        }
    }
}
