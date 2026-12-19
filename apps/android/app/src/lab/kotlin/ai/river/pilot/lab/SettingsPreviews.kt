package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Settings1States : SceneParameters(Group.Settings, 0)

@Preview(group = "Settings & recovery", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Settings1Preview(@PreviewParameter(Settings1States::class) id: String) {
    PreviewScene(id)
}

internal class Settings2States : SceneParameters(Group.Settings, 7)

@Preview(group = "Settings & recovery", name = "8–14", widthDp = 402, heightDp = 874)
@Composable
private fun Settings2Preview(@PreviewParameter(Settings2States::class) id: String) {
    PreviewScene(id)
}

internal class Settings3States : SceneParameters(Group.Settings, 14)

@Preview(group = "Settings & recovery", name = "15–21", widthDp = 402, heightDp = 874)
@Composable
private fun Settings3Preview(@PreviewParameter(Settings3States::class) id: String) {
    PreviewScene(id)
}

internal class Settings4States : SceneParameters(Group.Settings, 21)

@Preview(group = "Settings & recovery", name = "22–23", widthDp = 402, heightDp = 874)
@Composable
private fun Settings4Preview(@PreviewParameter(Settings4States::class) id: String) {
    PreviewScene(id)
}
