package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.ItemKind
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal data class TurnStop(val row: LoadedRow, val preview: String)

internal suspend fun NavigationSource.turns(
    messageLabel: String,
    attachmentLabel: String,
): List<TurnStop> = buildList {
    entries.forEachIndexed { index, entry ->
        currentCoroutineContext().ensureActive()
        val item = message(entry) ?: return@forEachIndexed
        if (item.kind != ItemKind.User || item.from != null) return@forEachIndexed
        val text =
            when {
                item.isQuestionReply ->
                    item.recordedQuestions.firstOrNull()?.answer?.label.orEmpty()
                else -> item.message?.page?.text ?: item.text
            }
        val preview =
            text.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }?.preview(90)
                ?: if (item.attachments.isNullOrEmpty()) messageLabel else attachmentLabel
        add(TurnStop(LoadedRow(item.id, index), preview))
    }
}

/** Compare the stops on the worker, never in composition or the drag gesture. */
private class TurnIndex(val stops: List<TurnStop>) {
    val positions = stops.indices.associateBy { stops[it].row.id }
}

/** The track is a still handle at rest. Only the drag draws ticks, never more than 28. */
@Composable
internal fun BoxScope.TurnScrubber(
    source: NavigationSource,
    revision: Int,
    onJump: (LoadedRow) -> Unit,
) {
    val message = stringResource(R.string.common_message)
    val attachment = stringResource(R.string.turn_attachment)
    var turns by remember { mutableStateOf(TurnIndex(emptyList())) }
    // Streaming deltas to the assistant's reply don't change the user's turns.
    LaunchedEffect(revision, source.docked, source.queued, message, attachment) {
        val previous = turns
        turns =
            withContext(Dispatchers.Default) {
                val next = source.turns(message, attachment)
                if (previous.stops == next) previous else TurnIndex(next)
            }
    }
    val stops = turns.stops
    if (stops.size < 2) return
    val jump by rememberUpdatedState(onJump)
    val haptic = LocalHapticFeedback.current
    val label = stringResource(R.string.turn_scrubber)
    val ink = MaterialTheme.colorScheme.onSurface
    var selected by remember(turns) { mutableStateOf<Int?>(null) }
    var steppedId by remember { mutableStateOf<String?>(null) }
    val stepped =
        remember(turns, steppedId) { steppedId?.let { turns.positions[it] } ?: stops.lastIndex }
    fun go(index: Int): Boolean {
        val row = stops.getOrNull(index)?.row ?: return false
        steppedId = row.id
        jump(row)
        return true
    }
    var y by remember { mutableFloatStateOf(0f) }
    val position = stringResource(R.string.turn_position, stepped + 1, stops.size)
    Canvas(
        Modifier.align(Alignment.CenterEnd)
            .padding(vertical = 10.dp)
            .width(22.dp)
            .fillMaxHeight()
            .testTag("turn-scrubber")
            .semantics {
                contentDescription = label
                stateDescription = "$position: ${stops[stepped].preview}"
                progressBarRangeInfo =
                    ProgressBarRangeInfo(
                        stepped.toFloat(),
                        0f..stops.lastIndex.toFloat(),
                        stops.size - 2,
                    )
                setProgress { value ->
                    value.isFinite() && go(value.roundToInt().coerceIn(stops.indices))
                }
            }
            .onKeyEvent { event ->
                event.type == KeyEventType.KeyDown &&
                    when (event.key) {
                        Key.DirectionUp -> go(stepped - 1)
                        Key.DirectionDown -> go(stepped + 1)
                        else -> false
                    }
            }
            .focusable()
            .pointerInput(turns) {
                fun pick(at: Float) {
                    val height = size.height.coerceAtLeast(1)
                    y = (at - 24.dp.toPx()).coerceIn(0f, (height - 64.dp.toPx()).coerceAtLeast(0f))
                    val next = (at / height * stops.size).toInt().coerceIn(stops.indices)
                    if (next == selected) return
                    selected = next
                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    go(next)
                }
                awaitEachGesture {
                    val down = awaitFirstDown()
                    down.consume()
                    try {
                        pick(down.position.y)
                        drag(down.id) { change ->
                            change.consume()
                            pick(change.position.y)
                        }
                    } finally {
                        selected = null
                    }
                }
            }
    ) {
        val rtl = layoutDirection == LayoutDirection.Rtl
        val x = if (rtl) 4.dp.toPx() else size.width - 4.dp.toPx()
        val index = selected
        if (index == null) {
            val radius = minOf(17.dp.toPx(), center.y)
            drawLine(
                ink.copy(alpha = 0.35f),
                Offset(x, center.y - radius),
                Offset(x, center.y + radius),
                3.dp.toPx(),
                StrokeCap.Round,
            )
        } else {
            val count = minOf(28, stops.size)
            val marked = index * count / stops.size
            repeat(count) { tick ->
                val top = (tick + 0.5f) * size.height / count
                val length = if (tick == marked) 14.dp else 7.dp
                drawLine(
                    if (tick == marked) ink else ink.copy(alpha = 0.45f),
                    Offset(x + if (rtl) length.toPx() else -length.toPx(), top),
                    Offset(x, top),
                    2.dp.toPx(),
                    StrokeCap.Round,
                )
            }
        }
    }
    selected?.let { index ->
        Surface(
            Modifier.align(Alignment.TopEnd)
                .padding(end = 28.dp, top = 10.dp)
                .offset { IntOffset(0, y.roundToInt()) }
                .width(230.dp)
                .testTag("turn-scrubber-preview"),
            color = ConversationColors.card,
            shape = MaterialTheme.shapes.medium,
            shadowElevation = 4.dp,
        ) {
            Column(Modifier.padding(horizontal = 10.dp, vertical = 7.dp)) {
                Text(
                    position,
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    stops[index].preview,
                    style = MaterialTheme.typography.bodySmall,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
