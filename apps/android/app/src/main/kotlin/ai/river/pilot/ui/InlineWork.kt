package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadStore
import ai.river.pilot.kit.ToolCall
import ai.river.pilot.kit.WorkPreview
import ai.river.pilot.kit.workPreviews
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp

// The transcript's lazy list sees one entry regardless of expansion. Bound its composition cost.
private const val INLINE_STEPS = 12

@Composable
internal fun InlineWork(
    store: ThreadStore,
    thread: ThreadKey,
    members: List<Item>,
    showAll: () -> Unit,
    collapse: () -> Unit,
) {
    var attempt by remember { mutableIntStateOf(0) }
    val recent = remember(members) { members.takeLast(INLINE_STEPS) }
    val rows = workRows(store, thread, recent, attempt)
    val clipped = members.size > INLINE_STEPS || rows.size > INLINE_STEPS
    Column(
        Modifier.fillMaxWidth().padding(start = 12.dp).testTag("inline-work"),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        if (clipped) {
            TextButton(onClick = showAll) { Text(stringResource(R.string.chat_more_steps)) }
        }
        for (row in rows.takeLast(INLINE_STEPS)) {
            key(row.id) {
                when (row) {
                    is WorkRow.Loading -> Note(stringResource(R.string.work_loading))
                    is WorkRow.Failed -> {
                        Note(stringResource(R.string.work_steps_failed))
                        TextButton(onClick = { attempt++ }) {
                            Text(stringResource(R.string.work_retry))
                        }
                    }
                    is WorkRow.Step -> {
                        val step = row.item
                        if (step.kind == ItemKind.Tool && step.tool != null) {
                            ToolDetail(store, thread, step, inline = true)
                        } else if (step.kind == ItemKind.Error) {
                            TranscriptError(step) { store.fullText(thread, step) }
                        } else {
                            val text = step.shownText
                            Note(step.kind.name)
                            SelectionContainer {
                                Text(
                                    text.take(1200),
                                    maxLines = 6,
                                    overflow = TextOverflow.Ellipsis,
                                    style = MaterialTheme.typography.bodyMedium,
                                )
                            }
                        }
                    }
                }
            }
        }
        TextButton(onClick = collapse) { Text(stringResource(R.string.chat_collapse_work)) }
    }
}

@Composable
internal fun InlineArguments(tool: ToolCall) {
    val previews = remember(tool.name, tool.arguments) { tool.workPreviews() }
    val added = RiverPilotPalette.success
    val removed = RiverPilotPalette.error
    for (preview in previews) {
        Column(
            Modifier.fillMaxWidth()
                .background(RiverPilotPalette.inset, MaterialTheme.shapes.small)
                .padding(10.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (preview.label.isNotEmpty())
                Text(
                    preview.label.take(512),
                    style = MaterialTheme.typography.labelMedium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            val code =
                remember(preview, added, removed) {
                    buildAnnotatedString {
                        preview.lines.forEachIndexed { index, line ->
                            if (index > 0) append('\n')
                            when (line.change) {
                                WorkPreview.Change.Added ->
                                    withStyle(SpanStyle(color = added)) { append("+ ${line.text}") }
                                WorkPreview.Change.Removed ->
                                    withStyle(SpanStyle(color = removed)) {
                                        append("− ${line.text}")
                                    }
                                WorkPreview.Change.Context -> append("  ${line.text}")
                            }
                        }
                    }
                }
            SelectionContainer {
                Text(
                    code,
                    Modifier.horizontalScroll(rememberScrollState()),
                    fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        }
    }
    if (
        previews.any { it.clipped } ||
            (previews.isEmpty() && tool.output == null && tool.outputBytes == null)
    )
        Note(stringResource(R.string.chat_work_preview))
}
