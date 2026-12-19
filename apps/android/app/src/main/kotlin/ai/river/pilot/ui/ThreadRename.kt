package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.Action
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadStore
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.launch

@Composable
internal fun RenameThreadMenuItem(onClick: () -> Unit) {
    ThreadMenuItem(ThreadGlyph.Rename, stringResource(R.string.thread_rename), onClick = onClick)
}

@Composable
internal fun RenameThreadDialog(store: ThreadStore, key: ThreadKey, onClose: () -> Unit) {
    val host by
        remember(store, key.host) { store.observeHost(key.host) }
            .collectAsStateWithLifecycle(store.host(key.host))
    val current = host?.snapshot?.titles?.get(key.thread)
    val available = host?.canRenameThread(key.thread) == true
    RenameThreadForm(key, current, available, onClose) {
        store.act(key.host, Action.SetTitle(key.thread, it))
    }
}

@Composable
internal fun RenameThreadForm(
    key: ThreadKey,
    current: String?,
    available: Boolean,
    onClose: () -> Unit,
    save: suspend (String) -> Boolean,
) {
    var title by remember(key) { mutableStateOf(current.orEmpty()) }
    var saving by remember(key) { mutableStateOf(false) }
    var failed by remember(key) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    fun validTitle() =
        title.trim().takeIf { !saving && available && it.isNotEmpty() && it != current }
    fun submit() {
        val next = validTitle() ?: return
        saving = true
        scope.launch {
            if (save(next)) onClose()
            else {
                failed = true
                saving = false
            }
        }
    }
    CompactDialog(
        onDismissRequest = { if (!saving) onClose() },
        title = stringResource(R.string.thread_rename_title),
        text = {
            CompactDialogField(
                value = title,
                onValueChange = {
                    title = it
                    failed = false
                },
                placeholder = stringResource(R.string.thread_rename_field),
                enabled = !saving,
                clearLabel = stringResource(R.string.thread_rename_clear),
                onDone = ::submit,
                modifier = Modifier.testTag("rename-field"),
            )
            if (!saving && (!available || failed)) {
                Text(
                    stringResource(
                        if (available) R.string.thread_rename_failed
                        else R.string.thread_rename_unavailable
                    ),
                    color = MaterialTheme.colorScheme.error,
                )
            }
        },
    ) {
        DialogAction(stringResource(R.string.common_cancel), onClose, enabled = !saving)
        DialogAction(
            stringResource(
                if (saving) R.string.thread_rename_saving else R.string.conversation_save
            ),
            primary = true,
            enabled = validTitle() != null,
            onClick = ::submit,
            modifier = Modifier.testTag("rename-save"),
        )
    }
}
