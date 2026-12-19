package ai.river.pilot.lab

import ai.river.pilot.PaletteChoice
import ai.river.pilot.readingPercentRange
import ai.river.pilot.ui.CompactDialog
import ai.river.pilot.ui.DialogAction
import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp

internal val displaySaver =
    listSaver<Display, Any>(
        save = {
            listOf(it.viewport, it.mode, it.palette, it.font, it.reading, it.rtl, it.longText)
        },
        restore = {
            Display(
                it[0] as Viewport,
                it[1] as Mode,
                it[2] as PaletteChoice,
                it[3] as Int,
                it[4] as Int,
                it[5] as Boolean,
                it[6] as Boolean,
            )
        },
    )

@Composable
internal fun LabControls(
    scene: Scene?,
    display: Display,
    change: (Display) -> Unit,
    open: (String) -> Unit,
    close: () -> Unit,
    fullScreen: () -> Unit,
) {
    val context = LocalContext.current
    CompactDialog(
        onDismissRequest = close,
        title = scene?.name ?: "Display",
        text = {
            if (scene != null)
                Options(
                    scene.group.title,
                    SceneCatalog.scenes.filter { it.group == scene.group },
                    scene,
                    { it.id },
                ) {
                    open(it.id)
                }
            Options("Appearance", Mode.entries, display.mode) { change(display.copy(mode = it)) }
            Options(
                "Palette",
                PaletteChoice.entries,
                display.palette,
                { stringResource(it.label) },
            ) {
                change(display.copy(palette = it))
            }
            Options(
                "Viewport · simulations are scaled",
                Viewport.entries,
                display.viewport,
                { it.label },
            ) {
                change(display.copy(viewport = it))
            }
            Options("System font", fontScales, display.font, { "$it%" }) {
                change(display.copy(font = it))
            }
            Options("App text", readingPercentRange.toList(), display.reading, { "$it%" }) {
                change(display.copy(reading = it))
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(
                    display.rtl,
                    { change(display.copy(rtl = !display.rtl)) },
                    { Text("RTL") },
                )
                FilterChip(
                    display.longText,
                    { change(display.copy(longText = !display.longText)) },
                    { Text("Long text") },
                )
            }
            if (scene != null)
                TextButton({
                    val clip = ClipData.newPlainText("Lab scene", display.describe(scene))
                    context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
                }) {
                    Text("Copy scene")
                }
        },
    ) {
        if (scene != null) DialogAction("Full screen", fullScreen, Modifier.testTag("lab-full"))
        DialogAction("Done", close, Modifier.testTag("lab-done"), primary = true)
    }
}

@Composable
private fun <T> Options(
    title: String,
    values: List<T>,
    current: T,
    label: @Composable (T) -> String = { it.toString() },
    choose: (T) -> Unit,
) {
    Text(title, Modifier.padding(top = 8.dp), style = MaterialTheme.typography.labelMedium)
    Row(
        Modifier.horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        values.forEach { value ->
            FilterChip(value == current, { choose(value) }, { Text(label(value)) })
        }
    }
}
