package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Threads1States : SceneParameters(Group.Threads, 0)

@Preview(group = "Threads & warps", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Threads1Preview(@PreviewParameter(Threads1States::class) id: String) {
    PreviewScene(id)
}

internal class Threads2States : SceneParameters(Group.Threads, 7)

@Preview(group = "Threads & warps", name = "8–14", widthDp = 402, heightDp = 874)
@Composable
private fun Threads2Preview(@PreviewParameter(Threads2States::class) id: String) {
    PreviewScene(id)
}

internal class Threads3States : SceneParameters(Group.Threads, 14)

@Preview(group = "Threads & warps", name = "15–21", widthDp = 402, heightDp = 874)
@Composable
private fun Threads3Preview(@PreviewParameter(Threads3States::class) id: String) {
    PreviewScene(id)
}

internal class Threads4States : SceneParameters(Group.Threads, 21)

@Preview(group = "Threads & warps", name = "22–27", widthDp = 402, heightDp = 874)
@Composable
private fun Threads4Preview(@PreviewParameter(Threads4States::class) id: String) {
    PreviewScene(id)
}
