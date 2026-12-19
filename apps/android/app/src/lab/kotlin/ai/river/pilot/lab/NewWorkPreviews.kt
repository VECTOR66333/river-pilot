package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class NewWork1States : SceneParameters(Group.NewWork, 0)

@Preview(group = "New work & folders", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun NewWork1Preview(@PreviewParameter(NewWork1States::class) id: String) {
    PreviewScene(id)
}

internal class NewWork2States : SceneParameters(Group.NewWork, 7)

@Preview(group = "New work & folders", name = "8–14", widthDp = 402, heightDp = 874)
@Composable
private fun NewWork2Preview(@PreviewParameter(NewWork2States::class) id: String) {
    PreviewScene(id)
}

internal class NewWork3States : SceneParameters(Group.NewWork, 14)

@Preview(group = "New work & folders", name = "15–17", widthDp = 402, heightDp = 874)
@Composable
private fun NewWork3Preview(@PreviewParameter(NewWork3States::class) id: String) {
    PreviewScene(id)
}
