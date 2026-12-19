package ai.river.pilot.lab

import ai.river.pilot.PaletteChoice
import androidx.compose.runtime.compositionLocalOf

internal val LocalLabPalette = compositionLocalOf { PaletteChoice.Default }
internal val LocalPureBlack = compositionLocalOf { false }
internal val LocalReadingPercent = compositionLocalOf { 100 }

internal val LocalOpenScene = compositionLocalOf<(String) -> Unit> { {} }
internal val LocalLongText = compositionLocalOf { false }
