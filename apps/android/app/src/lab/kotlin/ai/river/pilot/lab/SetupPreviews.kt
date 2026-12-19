package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Setup1States : SceneParameters(Group.Setup, 0)

@Preview(group = "Setup", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Setup1Preview(@PreviewParameter(Setup1States::class) id: String) {
    PreviewScene(id)
}

internal class Setup2States : SceneParameters(Group.Setup, 7)

@Preview(group = "Setup", name = "8–8", widthDp = 402, heightDp = 874)
@Composable
private fun Setup2Preview(@PreviewParameter(Setup2States::class) id: String) {
    PreviewScene(id)
}
