package ai.river.pilot.lab

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.tooling.preview.PreviewParameter

internal class Questions1States : SceneParameters(Group.Questions, 0)

@Preview(group = "Questions & approvals", name = "1–7", widthDp = 402, heightDp = 874)
@Composable
private fun Questions1Preview(@PreviewParameter(Questions1States::class) id: String) {
    PreviewScene(id)
}

internal class Questions2States : SceneParameters(Group.Questions, 7)

@Preview(group = "Questions & approvals", name = "8–9", widthDp = 402, heightDp = 874)
@Composable
private fun Questions2Preview(@PreviewParameter(Questions2States::class) id: String) {
    PreviewScene(id)
}
