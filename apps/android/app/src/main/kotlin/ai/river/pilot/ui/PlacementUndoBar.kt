package ai.river.pilot.ui

import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.PlacementMove
import ai.river.pilot.kit.PlacementUndo
import ai.river.pilot.kit.ThreadKey
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.hoverable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.delay

@Composable
internal fun PlacementErrors(history: PlacementUndo) {
    val errors by history.errors.collectAsStateWithLifecycle()
    if (errors.isEmpty()) return
    AlertDialog(
        onDismissRequest = history::acknowledgeErrors,
        text = {
            Text(errors.joinToString("\n\n"), Modifier.verticalScroll(rememberScrollState()))
        },
        confirmButton = { TextButton(onClick = history::acknowledgeErrors) { Text("OK") } },
    )
}

/** Only the visible details, not the command receipts held by the undo history. */
internal data class MoveSummary(
    val key: ThreadKey,
    val title: String,
    val target: Placement,
    val token: String,
    val pending: Boolean = false,
    val undoing: Boolean = false,
    val retryUndo: Boolean = false,
    val uncertain: Boolean = false,
) {
    constructor(
        move: PlacementMove
    ) : this(
        move.key,
        move.title,
        move.target,
        move.token,
        move.pending,
        move.undoing,
        move.retryUndo,
        move.uncertain,
    )
}

private val MoveSummary.label: String
    get() =
        when {
            undoing -> "Undoing…"
            pending -> if (target == Placement.Backlog) "Moving to Backlog…" else "Retiring…"
            retryUndo -> if (uncertain) "Undo unconfirmed" else "Undo failed"
            uncertain -> "Move unconfirmed"
            target == Placement.Backlog -> "Moved to Backlog"
            else -> "Retired"
        }

private fun summary(moves: List<MoveSummary>): String {
    if (moves.size == 1) return moves.first().label
    val counts =
        moves
            .groupingBy { move ->
                when {
                    move.undoing -> "undoing"
                    move.pending -> "moving"
                    move.retryUndo -> "to retry"
                    move.uncertain -> "unconfirmed"
                    move.target == Placement.Backlog -> "backlogged"
                    else -> "retired"
                }
            }
            .eachCount()
    return counts.entries.joinToString(" · ") { "${it.value} ${it.key}" }
}

@Composable
internal fun PlacementUndoBar(
    history: PlacementUndo,
    batch: List<PlacementMove>,
    expanded: Boolean,
    toggle: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PlacementBarContent(
        remember(batch) { batch.map(::MoveSummary) },
        expanded,
        toggle,
        undo = { history.undo(it) },
        dismiss = history::dismiss,
        modifier = modifier,
    ) { paused ->
        DisposableEffect(history, paused) {
            history.pause(paused)
            onDispose { history.pause(false) }
        }
        Countdown(history, paused || batch.any { it.pending || it.undoing })
    }
}

@Composable
internal fun PlacementBarContent(
    batch: List<MoveSummary>,
    expanded: Boolean,
    toggle: () -> Unit,
    undo: (String) -> Unit,
    dismiss: () -> Unit,
    modifier: Modifier = Modifier,
    countdown: @Composable (Boolean) -> Unit,
) {
    val source = remember { MutableInteractionSource() }
    val hovered by source.collectIsHoveredAsState()
    var focused by remember { mutableStateOf(false) }
    val paused = expanded || hovered || focused
    BackHandler(expanded, toggle)
    val latest = batch.firstOrNull { !it.undoing }
    val next = latest ?: batch.first()
    Surface(
        modifier
            .padding(horizontal = 12.dp)
            .fillMaxWidth()
            .testTag("placement-bar")
            .hoverable(source)
            .onFocusChanged { focused = it.hasFocus }
            .focusGroup(),
        shape = RoundedCornerShape(18.dp),
        color = RiverPilotPalette.card,
        contentColor = RiverPilotPalette.ink,
        border = BorderStroke(0.5.dp, RiverPilotPalette.border),
        shadowElevation = 2.dp,
    ) {
        Column {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Row(
                    Modifier.weight(1f)
                        .testTag("placement-summary")
                        .clickable(
                            role = Role.Button,
                            onClickLabel = if (expanded) "Collapse moves" else "Show moves",
                            onClick = toggle,
                        )
                        .heightIn(min = 58.dp)
                        .padding(start = 10.dp, top = 6.dp, bottom = 6.dp)
                        .semantics { liveRegion = LiveRegionMode.Polite },
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(
                        if (expanded) Icons.Default.KeyboardArrowDown
                        else Icons.Default.KeyboardArrowUp,
                        null,
                        Modifier.size(20.dp),
                    )
                    Column(Modifier.padding(start = 6.dp)) {
                        Text(
                            summary(batch),
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text(
                            if (batch.size == 1) next.title
                            else "Latest: ${next.title} · ${next.label}",
                            style = MaterialTheme.typography.bodySmall,
                            color = RiverPilotPalette.muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                Button(
                    colors =
                        ButtonDefaults.buttonColors(
                            containerColor = RiverPilotPalette.ink,
                            contentColor = RiverPilotPalette.card,
                        ),
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp),
                    enabled = latest != null,
                    modifier = Modifier.testTag("placement-undo"),
                    onClick = {
                        if (expanded) batch.forEach { undo(it.token) } else undo(next.token)
                    },
                ) {
                    Text(
                        when {
                            expanded && batch.size > 1 -> "Undo all"
                            next.retryUndo -> "Retry undo"
                            batch.size == 1 -> "Undo"
                            else -> "Undo last"
                        }
                    )
                }
                IconButton(onClick = dismiss) {
                    Icon(Icons.Default.Close, "Dismiss undo", Modifier.size(18.dp))
                }
            }
            if (expanded) {
                val newest =
                    remember(batch) { batch.distinctBy { it.key }.map { it.token }.toSet() }
                LazyColumn(Modifier.weight(1f, fill = false).testTag("placement-moves")) {
                    items(batch, key = { it.token }) { move ->
                        HorizontalDivider(color = RiverPilotPalette.border)
                        Row(
                            Modifier.fillMaxWidth().padding(horizontal = 14.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Column(Modifier.weight(1f).padding(vertical = 6.dp)) {
                                Text(
                                    move.title,
                                    style = MaterialTheme.typography.bodyMedium,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    move.label,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = RiverPilotPalette.muted,
                                )
                            }
                            TextButton(
                                enabled = !move.undoing && move.token in newest,
                                modifier = Modifier.testTag("undo-${move.token}"),
                                onClick = { undo(move.token) },
                            ) {
                                Text(if (move.retryUndo) "Retry undo" else "Undo")
                            }
                        }
                    }
                }
            }
            countdown(paused)
        }
    }
}

@Composable
private fun Countdown(history: PlacementUndo, paused: Boolean) {
    var fraction by remember(history) { mutableFloatStateOf(history.fraction()) }
    LaunchedEffect(history, paused) {
        fraction = history.fraction()
        while (!paused && fraction > 0) {
            delay(16)
            fraction = history.fraction()
        }
    }
    PlacementCountdown { fraction }
}

@Composable
internal fun PlacementCountdown(fraction: () -> Float) {
    val color = RiverPilotPalette.ink
    Canvas(Modifier.fillMaxWidth().padding(horizontal = 12.dp).height(2.dp)) {
        drawRect(color.copy(alpha = .12f))
        drawRect(color.copy(alpha = .65f), size = Size(size.width * fraction(), size.height))
    }
}
