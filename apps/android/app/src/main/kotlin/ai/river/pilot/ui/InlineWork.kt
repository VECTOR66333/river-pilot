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
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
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
    id: String,
    store: ThreadStore,
    thread: ThreadKey,
    members: List<Item>,
    showAll: () -> Unit,
    collapse: () -> Unit,
) {
    var attempt by remember { mutableIntStateOf(0) }
    val recent = remember(members) { members.takeLast(INLINE_STEPS) }
    val rows = workRows(store, thread, recent, attempt)
    InlineWorkContent(
        id,
        rows,
        members.size,
        showAll,
        collapse,
        retry = { attempt++ },
        tool = { ToolDetail(store, thread, it, inline = true) },
        readFullText = { store.fullText(thread, it) },
    )
}

@Composable
internal fun InlineWorkContent(
    id: String,
    rows: List<WorkRow>,
    memberCount: Int,
    showAll: () -> Unit,
    collapse: () -> Unit,
    retry: () -> Unit,
    tool: @Composable (Item) -> Unit,
    readFullText: suspend (Item) -> String,
) {
    val clipped = memberCount > INLINE_STEPS || rows.size > INLINE_STEPS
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
                        TextButton(onClick = retry) { Text(stringResource(R.string.work_retry)) }
                    }
                    is WorkRow.Step -> {
                        val step = row.item
                        if (step.kind == ItemKind.Tool && step.tool != null) {
                            tool(step)
                        } else if (step.kind == ItemKind.Error) {
                            TranscriptError(step) { readFullText(step) }
                        } else if (step.kind == ItemKind.Reasoning) {
                            InlineReasoning(step, showAll)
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
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            val openLabel = stringResource(R.string.conversation_open_work)
            TextButton(onClick = collapse) { Text(stringResource(R.string.chat_collapse_work)) }
            TextButton(
                onClick = showAll,
                modifier =
                    Modifier.testTag("work-sheet-$id").semantics { contentDescription = openLabel },
            ) {
                Text(stringResource(R.string.work_details_label))
            }
        }
    }
}

@Composable
private fun InlineReasoning(step: Item, showAll: () -> Unit) {
    var expanded by rememberSaveable(step.id) { mutableStateOf(false) }
    val state = stringResource(if (expanded) R.string.work_expanded else R.string.work_collapsed)
    Row(
        Modifier.fillMaxWidth()
            .clickable(role = Role.Button) { expanded = !expanded }
            .heightIn(min = RiverPilotMetrics.touchTarget)
            .testTag("inline-reasoning-${step.id}")
            .semantics { stateDescription = state },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Note(
            stringResource(R.string.work_reasoning),
            if (expanded) Modifier.weight(1f) else Modifier,
        )
        if (!expanded)
            Text(
                step.text.take(160),
                Modifier.weight(1f),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                style = MaterialTheme.typography.bodyMedium,
            )
        Icon(if (expanded) Icons.Filled.KeyboardArrowUp else Icons.Filled.KeyboardArrowDown, null)
    }
    if (expanded) {
        val text =
            remember(step.text) { step.text.take(1200).lineSequence().take(24).joinToString("\n") }
        SelectionContainer { Text(text, style = MaterialTheme.typography.bodyMedium) }
        if (step.textBytes != null || step.text.length > text.length)
            TextButton(onClick = showAll) { Text(stringResource(R.string.conversation_open_work)) }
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
