package ai.river.pilot.lab

import ai.river.pilot.PaletteChoice
import ai.river.pilot.readingPercentRange
import ai.river.pilot.ui.LocalCopyMessage
import ai.river.pilot.ui.LocalDisplayTime
import ai.river.pilot.ui.RiverPilotTheme
import ai.river.pilot.ui.ThreadPanes
import android.content.Intent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.scale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import java.time.Instant

internal enum class Viewport(val label: String, val width: Int, val height: Int) {
    Device("Device", 0, 0),
    Compact("Compact", 320, 640),
    Reference("Phone", 402, 874),
    Landscape("Landscape", 874, 402),
    Wide("Wide", 1100, 874),
    BelowSplit("839 dp", 839, 874),
    Split("840 dp", 840, 874),
}

internal enum class Mode {
    Light,
    Dark,
    Black,
}

internal val fontScales = listOf(100, 130, 150, 200)

internal data class Display(
    val viewport: Viewport = Viewport.Device,
    val mode: Mode = Mode.Light,
    val palette: PaletteChoice = PaletteChoice.Default,
    val font: Int = 100,
    val reading: Int = 100,
    val rtl: Boolean = false,
    val longText: Boolean = false,
) {
    fun describe(scene: Scene) =
        "--es scene ${scene.id} --es viewport $viewport --es mode $mode --es palette $palette --ei font $font --ei reading $reading --ez rtl $rtl --ez longText $longText"

    companion object {
        fun from(intent: Intent) =
            Display(
                viewport =
                    Viewport.entries.firstOrNull { it.name == intent.getStringExtra("viewport") }
                        ?: Viewport.Device,
                mode =
                    Mode.entries.firstOrNull { it.name == intent.getStringExtra("mode") }
                        ?: Mode.Light,
                palette =
                    PaletteChoice.entries.firstOrNull {
                        it.name == intent.getStringExtra("palette")
                    } ?: PaletteChoice.Default,
                font = intent.getIntExtra("font", 100).takeIf { it in fontScales } ?: 100,
                reading =
                    intent.getIntExtra("reading", 100).takeIf { it in readingPercentRange } ?: 100,
                rtl = intent.getBooleanExtra("rtl", false),
                longText = intent.getBooleanExtra("longText", false),
            )
    }
}

private val sampleTime = Instant.parse("2026-01-15T12:00:00Z").toEpochMilli()
private val localLinks =
    object : UriHandler {
        override fun openUri(uri: String) = Unit
    }

@Composable
internal fun SceneHost(
    scene: Scene,
    display: Display,
    reset: Int = 0,
    open: (String) -> Unit = {},
) {
    val viewport = display.viewport
    BoxWithConstraints(Modifier.fillMaxSize().clipToBounds(), contentAlignment = Alignment.Center) {
        val frame =
            if (viewport == Viewport.Device) Modifier.fillMaxSize()
            else {
                val width = viewport.width.dp
                val height = viewport.height.dp
                Modifier.requiredSize(width, height)
                    .scale(minOf(maxWidth / width, maxHeight / height))
            }
        Box(frame) {
            CompositionLocalProvider(
                // Never copy in-scene edits into the activity's saved-state bundle.
                LocalSaveableStateRegistry provides null,
                LocalLabPalette provides display.palette,
                LocalPureBlack provides (display.mode == Mode.Black),
                LocalReadingPercent provides display.reading,
                LocalOpenScene provides open,
                LocalLongText provides display.longText,
                LocalUriHandler provides localLinks,
                LocalCopyMessage provides { _, _, _ -> },
                LocalDisplayTime provides sampleTime,
                LocalLayoutDirection provides
                    if (display.rtl) LayoutDirection.Rtl else LayoutDirection.Ltr,
                LocalDensity provides Density(LocalDensity.current.density, display.font / 100f),
            ) {
                RiverPilotTheme(
                    display.mode != Mode.Light,
                    display.palette,
                    display.mode == Mode.Black,
                    display.reading,
                ) {
                    Surface(Modifier.fillMaxSize()) {
                        // A different scene or Reset disposes every job and overlay. Appearance
                        // edits do not.
                        key(scene.id, reset) {
                            when (scene.family) {
                                Family.Setup -> SetupScene(scene.id)
                                Family.Threads -> ThreadsScene(scene.id)
                                Family.Chat ->
                                    ThreadPanes(
                                        allowSplit = true,
                                        detailOpen = true,
                                        preferredWidth = remember { mutableFloatStateOf(0f) },
                                        features = emptyList(),
                                        list = { ThreadsPane() },
                                        detail = { ChatScene(scene.id) },
                                    )
                                Family.NewWork -> NewWorkScene(scene.id)
                                Family.Dashboard -> DashboardScene(scene.id)
                                Family.Components -> ComponentsScene(scene.id)
                            }
                        }
                    }
                }
            }
        }
    }
}
