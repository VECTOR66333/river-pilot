package ai.river.pilot.lab

import ai.river.pilot.PaletteChoice
import ai.river.pilot.R
import ai.river.pilot.kit.ThreadMark
import ai.river.pilot.ui.Caption
import ai.river.pilot.ui.RiverPilotMetrics
import ai.river.pilot.ui.RiverPilotPalette
import ai.river.pilot.ui.StateMark
import ai.river.pilot.ui.StatusColors
import ai.river.pilot.ui.colors
import ai.river.pilot.ui.localizedLabel
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp

private fun Color.argb() = "#" + toArgb().toUInt().toString(16).padStart(8, '0').uppercase()

@Composable
private fun Swatch(color: Color, name: String, modifier: Modifier = Modifier) {
    Column(modifier.width(110.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Spacer(
            Modifier.size(110.dp, 32.dp)
                .background(color, MaterialTheme.shapes.small)
                .border(1.dp, RiverPilotPalette.border, MaterialTheme.shapes.small)
        )
        Text(name, style = MaterialTheme.typography.labelLarge)
        Text(
            color.argb(),
            style = MaterialTheme.typography.labelMedium,
            fontFamily = FontFamily.Monospace,
            color = RiverPilotPalette.muted,
        )
    }
}

@Composable
internal fun PaletteSamples() {
    val active = RiverPilotPalette.colors
    val roles =
        with(active) {
            listOf(
                "Page" to page,
                "Canvas" to canvas,
                "Card" to card,
                "Inset" to inset,
                "Selected" to selected,
                "Border" to border,
                "Muted" to muted,
                "Subtle" to subtle,
                "Accent" to accent,
                "Unread" to unread,
                "Error" to error,
                "Success" to success,
                "Needs you" to RiverPilotPalette.needsYou,
                "Badge ink" to RiverPilotPalette.needsYouInk,
                "Ink" to RiverPilotPalette.ink,
            )
        }
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        roles.forEachIndexed { index, (label, color) ->
            Swatch(color, label, Modifier.testTag("swatch-$index"))
        }
    }
    Caption("Page · canvas · selected · accent · unread")
    for (choice in PaletteChoice.entries) {
        val colors = choice.colors(active.canvas.luminance() < 0.5f, LocalPureBlack.current)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(stringResource(choice.label), Modifier.weight(1f))
            for (color in
                listOf(colors.page, colors.canvas, colors.selected, colors.accent, colors.unread)) {
                Spacer(
                    Modifier.size(22.dp)
                        .background(color, CircleShape)
                        .border(1.dp, RiverPilotPalette.border, CircleShape)
                )
            }
        }
    }
}

@Composable
internal fun TypeSamples() {
    val styles =
        with(MaterialTheme.typography) {
            listOf(
                "Headline large" to headlineLarge,
                "Headline medium" to headlineMedium,
                "Headline small" to headlineSmall,
                "Title large" to titleLarge,
                "Title medium" to titleMedium,
                "Title small" to titleSmall,
                "Body large" to bodyLarge,
                "Body medium" to bodyMedium,
                "Body small" to bodySmall,
                "Label large" to labelLarge,
                "Label medium" to labelMedium,
                "Label small" to labelSmall,
            )
        }
    styles.forEachIndexed { index, (name, style) ->
        Row(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(name, Modifier.weight(1f).testTag("type-$index"), style = style)
            Caption("${style.fontSize.value.toInt()}/${style.lineHeight.value.toInt()} sp")
        }
    }
    val metrics =
        with(RiverPilotMetrics) {
            listOf(
                "Page margin" to pageMargin,
                "Touch target" to touchTarget,
                "Top bar" to topBarHeight,
            )
        }
    for ((name, dimension) in metrics) {
        Row(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(
                Modifier.width(RiverPilotMetrics.topBarHeight),
                contentAlignment = Alignment.CenterStart,
            ) {
                Spacer(
                    Modifier.width(dimension)
                        .height(6.dp)
                        .background(RiverPilotPalette.ink, CircleShape)
                )
            }
            Caption("$name · ${dimension.value.toInt()} dp")
        }
    }
}

@Composable
internal fun IconSamples() {
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        for (mark in ThreadMark.entries) {
            Column(Modifier.width(108.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    StateMark(mark, Modifier.testTag("status-${mark.name}"))
                    if (mark != ThreadMark.Unread) StateMark(mark, unread = true)
                }
                Caption(mark.localizedLabel())
            }
        }
    }
    Caption("Thread marks · standard and unread")
    val icons =
        listOf(
            R.drawable.ic_threads to "Threads",
            R.drawable.ic_threads_filled to "Threads active",
            R.drawable.ic_docs to "Docs",
            R.drawable.ic_docs_filled to "Docs active",
            R.drawable.ic_pull_request to "Pull requests",
            R.drawable.ic_chief to "Chief",
            R.drawable.ic_more_horiz to "More",
            R.drawable.ic_composer_model to "Model",
            R.drawable.ic_dictate to "Dictate",
            R.drawable.ic_thread_arrow_up to "Send",
            R.drawable.ic_transcript_error to "Error",
            R.drawable.ic_tool_document to "Document",
            R.drawable.ic_tool_terminal to "Terminal",
            R.drawable.ic_tool_web to "Web",
        )
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        for ((icon, label) in icons) {
            Column(Modifier.width(108.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Icon(painterResource(icon), null, Modifier.size(24.dp))
                Caption(label)
            }
        }
    }
}

@Composable
internal fun WarpSamples() {
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        repeat(14) { index ->
            Swatch(
                StatusColors.warp(index),
                "Warp ${index + 1}",
                Modifier.testTag("warp-color-$index"),
            )
        }
    }
}
