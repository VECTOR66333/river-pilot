package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Conversation1States : SceneParameters(Group.Conversation, 0)

@Preview(group = "Conversation", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Conversation1Preview(@PreviewParameter(Conversation1States::class) id: String) {
    PreviewScene(id)
}

internal class Conversation2States : SceneParameters(Group.Conversation, 7)

@Preview(group = "Conversation", name = "8–14", widthDp = 402, heightDp = 874)
@Composable
private fun Conversation2Preview(@PreviewParameter(Conversation2States::class) id: String) {
    PreviewScene(id)
}

internal class Conversation3States : SceneParameters(Group.Conversation, 14)

@Preview(group = "Conversation", name = "15–21", widthDp = 402, heightDp = 874)
@Composable
private fun Conversation3Preview(@PreviewParameter(Conversation3States::class) id: String) {
    PreviewScene(id)
}

internal class Conversation4States : SceneParameters(Group.Conversation, 21)

@Preview(group = "Conversation", name = "22–25", widthDp = 402, heightDp = 874)
@Composable
private fun Conversation4Preview(@PreviewParameter(Conversation4States::class) id: String) {
    PreviewScene(id)
}
