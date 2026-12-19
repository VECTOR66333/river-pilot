package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Running1States : SceneParameters(Group.Running, 0)

@Preview(group = "Running & queued work", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Running1Preview(@PreviewParameter(Running1States::class) id: String) {
    PreviewScene(id)
}

internal class Running2States : SceneParameters(Group.Running, 7)

@Preview(group = "Running & queued work", name = "8–9", widthDp = 402, heightDp = 874)
@Composable
private fun Running2Preview(@PreviewParameter(Running2States::class) id: String) {
    PreviewScene(id)
}
