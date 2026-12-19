package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Offline1States : SceneParameters(Group.Offline, 0)

@Preview(group = "Offline", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Offline1Preview(@PreviewParameter(Offline1States::class) id: String) {
    PreviewScene(id)
}
