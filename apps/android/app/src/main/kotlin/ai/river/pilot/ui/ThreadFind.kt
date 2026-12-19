package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.TranscriptEntry
import android.icu.text.Collator
import android.icu.text.RuleBasedCollator
import android.icu.text.SearchIterator
import android.icu.text.StringSearch
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.text.StringCharacterIterator
import java.util.IdentityHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/** Loaded, not just rendered, entries. Don't compare whole lists on each streaming update. */
internal class NavigationSource(
    val entries: List<TranscriptEntry>,
    val docked: Set<String>,
    val queued: Set<String>,
) {
    fun visible(entry: TranscriptEntry) =
        entry.id !in docked &&
            (entry !is TranscriptEntry.Message ||
                entry.item.kind != ItemKind.User ||
                entry.id !in queued)

    fun message(entry: TranscriptEntry): Item? =
        (entry as? TranscriptEntry.Message)?.takeIf(::visible)?.item

    override fun equals(other: Any?) =
        other is NavigationSource &&
            entries === other.entries &&
            docked == other.docked &&
            queued == other.queued

    override fun hashCode() = System.identityHashCode(entries)
}

internal data class LoadedRow(val id: String, val index: Int)

internal data class FindTarget(val row: LoadedRow, val query: String)

/** ICU returns offsets in the original UTF-16 text, even for accent-insensitive matches. */
internal class ThreadSearch(private val query: String) {
    private val collator =
        (Collator.getInstance() as RuleBasedCollator).apply {
            strength = Collator.PRIMARY
            // ICU StringSearch can't use a locale's numeric collation.
            numericCollation = false
            decomposition = Collator.CANONICAL_DECOMPOSITION
        }
    private var search: StringSearch? = null
    private var cache = IdentityHashMap<Item, Boolean>()

    fun inText(text: String): StringSearch {
        val target = StringCharacterIterator(text)
        return search?.apply { setTarget(target) }
            ?: StringSearch(query, target, collator).also { search = it }
    }

    private var lastPrefix: Any? = null
    private var lastResult = FindMatches()

    private fun matches(item: Item): Boolean {
        // Never search hidden diagnostic text or a recorded answer's agent prompt.
        val text =
            when {
                item.kind == ItemKind.Error -> ""
                item.isQuestionReply -> item.shownText
                else -> item.message?.page?.text ?: item.text
            }
        return query.isNotBlank() &&
            text.isNotEmpty() &&
            inText(text).let { it.first() != SearchIterator.DONE && it.matchLength > 0 }
    }

    suspend fun matches(source: NavigationSource, prefix: Any = source): FindMatches {
        // Streaming only revises the assistant tail. If its membership didn't change,
        // keep the existing row and position indexes without walking older messages.
        if (prefix === lastPrefix) {
            val tail = source.entries.lastOrNull()?.let(source::message)
            if (tail == null || matches(tail) == (lastResult.rows.lastOrNull()?.id == tail.id))
                return lastResult
        }
        val next = IdentityHashMap<Item, Boolean>()
        val rows = ArrayList<LoadedRow>()
        val positions = HashMap<String, Int>()
        source.entries.forEachIndexed { index, entry ->
            currentCoroutineContext().ensureActive()
            val item = source.message(entry) ?: return@forEachIndexed
            val matches = cache[item] ?: matches(item)
            next[item] = matches
            if (matches) {
                positions[item.id] = rows.size
                rows.add(LoadedRow(item.id, index))
            }
        }
        cache = next
        lastPrefix = prefix
        lastResult = FindMatches(query, rows, positions)
        return lastResult
    }
}

internal class FindMatches(
    val query: String = "",
    val rows: List<LoadedRow> = emptyList(),
    val positions: Map<String, Int> = emptyMap(),
)

internal class FindState {
    var matches by mutableStateOf(FindMatches())
        private set

    var index by mutableIntStateOf(0)
        private set

    val current
        get() = matches.rows.getOrNull(index)

    fun take(next: FindMatches) {
        index = current?.let { next.positions[it.id] } ?: next.rows.lastIndex.coerceAtLeast(0)
        matches = next
    }

    fun step(by: Int) {
        if (matches.rows.isNotEmpty()) index = (index + by).mod(matches.rows.size)
    }
}

@Composable
internal fun FindBar(
    source: NavigationSource,
    revision: Int,
    onTarget: (FindTarget?) -> Unit,
    onDone: () -> Unit,
    initial: FindMatches = remember { FindMatches() },
    initialIndex: Int = initial.rows.lastIndex,
) {
    val focus = remember { FocusRequester() }
    val find = remember {
        FindState().apply {
            take(initial)
            step(initialIndex - index)
        }
    }
    var text by rememberSaveable { mutableStateOf(initial.query) }
    val query = text.trim()
    val prefix = remember(revision, source.docked, source.queued) { Any() }
    val latest by rememberUpdatedState(source to prefix)
    val current = find.current
    val answered = query.isNotEmpty() && find.matches.query == query
    val canStep = answered && find.matches.rows.size > 1
    val label = stringResource(R.string.find_in_thread)
    BackHandler(onBack = onDone)
    LaunchedEffect(Unit) { focus.requestFocus() }
    LaunchedEffect(query) {
        if (query.isEmpty()) {
            find.take(FindMatches())
            return@LaunchedEffect
        }
        delay(120)
        val search = withContext(Dispatchers.Default) { ThreadSearch(query) }
        // A continuous stream must not restart the debounce forever. Search only changed
        // messages, taking the latest snapshot after each pass.
        snapshotFlow { latest }
            .collect { (input, token) ->
                find.take(withContext(Dispatchers.Default) { search.matches(input, token) })
                delay(120)
            }
    }
    LaunchedEffect(answered, current?.id, query) {
        onTarget(if (answered && current != null) FindTarget(current, query) else null)
    }
    Row(
        Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            Modifier.weight(1f)
                .background(ConversationColors.control, MaterialTheme.shapes.small)
                .heightIn(min = 48.dp)
                .padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            val colors = MaterialTheme.colorScheme
            BasicTextField(
                value = text,
                onValueChange = { text = it },
                singleLine = true,
                modifier =
                    Modifier.weight(1f).focusRequester(focus).testTag("find-field").semantics {
                        contentDescription = label
                    },
                textStyle = MaterialTheme.typography.bodyMedium.copy(color = colors.onSurface),
                cursorBrush = SolidColor(colors.primary),
                keyboardOptions =
                    KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions(onSearch = { if (canStep) find.step(-1) }),
                decorationBox = { field ->
                    Box {
                        if (text.isEmpty())
                            Text(
                                label,
                                style = MaterialTheme.typography.bodyMedium,
                                color = colors.onSurfaceVariant,
                                maxLines = 1,
                            )
                        field()
                    }
                },
            )
            if (answered)
                Text(
                    if (current == null) stringResource(R.string.search_no_matches)
                    else
                        stringResource(R.string.find_count, find.index + 1, find.matches.rows.size),
                    Modifier.widthIn(max = 84.dp)
                        .padding(start = 4.dp)
                        .testTag("find-count")
                        .semantics { liveRegion = LiveRegionMode.Polite },
                    overflow = TextOverflow.Ellipsis,
                    style = MaterialTheme.typography.labelSmall,
                    color = colors.onSurfaceVariant,
                    maxLines = 1,
                )
        }
        IconButton({ find.step(-1) }, Modifier.testTag("find-previous"), enabled = canStep) {
            Icon(Icons.Filled.KeyboardArrowUp, stringResource(R.string.find_previous))
        }
        IconButton({ find.step(1) }, Modifier.testTag("find-next"), enabled = canStep) {
            Icon(Icons.Filled.KeyboardArrowDown, stringResource(R.string.find_next))
        }
        IconButton(onDone, Modifier.testTag("find-done")) {
            Icon(Icons.Filled.Close, stringResource(R.string.docs_done))
        }
    }
}
