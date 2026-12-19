package ai.river.pilot.lab

import ai.river.pilot.PaletteChoice
import android.content.res.Configuration
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameterProvider
import kotlin.math.roundToInt

internal abstract class SceneParameters(group: Group, start: Int) :
    PreviewParameterProvider<String> {
    override val values =
        SceneCatalog.scenes
            .asSequence()
            .filter { it.group == group && Renderer.Studio in it.renderers }
            .drop(start)
            .take(7)
            .map { it.id }

    override fun getDisplayName(index: Int): String = values.elementAt(index)
}

@Composable
internal fun PreviewScene(id: String) {
    val scene = SceneCatalog.byId.getValue(id)
    SceneHost(
        scene,
        Display(
            mode = if (isSystemInDarkTheme()) Mode.Dark else Mode.Light,
            palette = scene.initialPalette,
            font = (LocalDensity.current.fontScale * 100).roundToInt(),
        ),
    )
}

internal val Scene.initialPalette
    get() =
        if (id == "sakura" || id == "sakura-threads") PaletteChoice.Sakura
        else PaletteChoice.Default

@Preview(group = "Review", name = "Light", widthDp = 402, heightDp = 874)
@Preview(
    group = "Review",
    name = "Dark",
    widthDp = 402,
    heightDp = 874,
    uiMode = Configuration.UI_MODE_NIGHT_YES,
)
@Composable
private fun ThreadListPreview() = PreviewScene("threads")

@Preview(group = "Review", name = "Narrow", widthDp = 320, heightDp = 640)
@Preview(group = "Review", name = "Large type", widthDp = 402, heightDp = 874, fontScale = 1.5f)
@Composable
private fun QuestionPreview() = PreviewScene("question-choice")

@Preview(group = "Review", name = "Wide", widthDp = 1100, heightDp = 874)
@Composable
private fun SplitPreview() = PreviewScene("chat")
