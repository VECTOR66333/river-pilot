package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Components1States : SceneParameters(Group.Components, 0)

@Preview(group = "Components", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Components1Preview(@PreviewParameter(Components1States::class) id: String) {
    PreviewScene(id)
}

internal class Components2States : SceneParameters(Group.Components, 7)

@Preview(group = "Components", name = "8–13", widthDp = 402, heightDp = 874)
@Composable
private fun Components2Preview(@PreviewParameter(Components2States::class) id: String) {
    PreviewScene(id)
}
