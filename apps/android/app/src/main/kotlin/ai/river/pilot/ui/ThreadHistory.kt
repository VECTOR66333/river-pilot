package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.DocSegment
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp

internal enum class EarlierHistory {
    None,
    Available,
    Loading,
}

@Stable
internal class ThreadHistory(showDocuments: Boolean = false) {
    companion object {
        val saver =
            Saver<ThreadHistory, Boolean>(save = { it.documents }, restore = ::ThreadHistory)
    }

    var documents by mutableStateOf(showDocuments)
    var earlier by mutableStateOf(EarlierHistory.None)
    var loadEarlier: () -> Unit = {}
}

@Composable
internal fun HistoryMenu(navigation: ThreadHistory, supportsDocs: Boolean, close: () -> Unit) {
    val earlier = navigation.earlier
    if (earlier != EarlierHistory.None) {
        val loading = earlier == EarlierHistory.Loading
        DropdownMenuItem(
            text = {
                Text(
                    stringResource(
                        if (loading) R.string.thread_loading_history
                        else R.string.thread_load_history
                    )
                )
            },
            enabled = !loading,
            modifier = Modifier.testTag("menu-load-earlier"),
            onClick = {
                close()
                navigation.loadEarlier()
            },
        )
    }
    if (supportsDocs) {
        DropdownMenuItem(
            text = { Text(stringResource(R.string.thread_documents)) },
            modifier = Modifier.testTag("menu-documents"),
            onClick = {
                close()
                navigation.documents = true
            },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ThreadDocuments(model: AppModel, hostId: String, dismiss: () -> Unit) {
    // The sheet's Android dialog leaves composition when the reader opens a document.
    val segment = rememberSaveable(hostId) { mutableStateOf(DocSegment.Plans) }
    ThreadDocumentsSheet(dismiss) {
        DocsScreen(model, bottomClearance = 16.dp, hostId = hostId, segmentState = segment)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ThreadDocumentsSheet(dismiss: () -> Unit, content: @Composable () -> Unit) {
    ModalBottomSheet(
        onDismissRequest = dismiss,
        sheetState =
            rememberBottomSheetState(
                SheetValue.Hidden,
                setOf(SheetValue.Hidden, SheetValue.Expanded),
            ),
    ) {
        content()
    }
}
