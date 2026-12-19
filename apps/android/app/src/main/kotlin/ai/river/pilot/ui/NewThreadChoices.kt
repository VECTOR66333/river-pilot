package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.ModelList
import ai.river.pilot.kit.NewThreadOptions
import ai.river.pilot.kit.QueuedThread
import ai.river.pilot.kit.RemoteFolder
import ai.river.pilot.kit.ThreadStarts
import ai.river.pilot.kit.ThreadStore
import ai.river.pilot.kit.cleanHostDisplayName
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun ComputerChoice(
    hosts: List<HostState>,
    options: NewThreadOptions?,
    attempted: Boolean,
    enabled: Boolean,
    onChoose: (String) -> Unit,
) {
    val id = options?.host
    var expanded by remember { mutableStateOf(false) }
    var changing by remember(id) { mutableStateOf<String?>(null) }
    val shown = hosts.firstOrNull { it.id == id }
    changing?.let { target ->
        AlertDialog(
            onDismissRequest = { changing = null },
            title = { Text("Change computer?") },
            text = {
                Text(
                    if (attempted)
                        "The first computer may already have started this thread. Switching resets the options and starts a separate thread when you send."
                    else "Switching resets the warp, folder, worktree and model choices."
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        changing = null
                        onChoose(target)
                    }
                ) {
                    Text("Change computer")
                }
            },
            dismissButton = { TextButton(onClick = { changing = null }) { Text("Cancel") } },
        )
    }
    Box {
        TextButton(
            onClick = { expanded = true },
            enabled = enabled,
            modifier = Modifier.testTag("new-thread-computer"),
        ) {
            Text(
                cleanHostDisplayName(shown?.name) ?: id ?: "Choose a computer",
                Modifier.weight(1f, false),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Icon(Icons.Filled.ArrowDropDown, contentDescription = "Computer")
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            for (host in hosts) {
                DropdownMenuItem(
                    text = {
                        val name = cleanHostDisplayName(host.name) ?: host.id
                        Text(if (host.hasCurrentSnapshot) name else "$name · Offline")
                    },
                    modifier = Modifier.testTag("new-thread-computer-${host.id}"),
                    onClick = {
                        expanded = false
                        if (host.id != id) {
                            if (attempted || id != null && options != NewThreadOptions(id))
                                changing = host.id
                            else onChoose(host.id)
                        }
                    },
                )
            }
        }
    }
}

@Composable
internal fun CreationChoices(
    model: AppModel,
    host: HostState,
    options: NewThreadOptions,
    enabled: Boolean,
    online: Boolean,
    onChoose: (NewThreadOptions) -> Unit,
) {
    var folder by remember(host.id) { mutableStateOf(false) }
    var models by remember(host.id) { mutableStateOf(false) }
    val settings = options.settings
    Column {
        TextButton(
            onClick = { folder = true },
            enabled = enabled,
            modifier = Modifier.testTag("new-thread-folder"),
        ) {
            Text(
                options.cwd ?: if (options.warp != null) "Warp’s folder" else "Default folder",
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        if (settings != null || online && host.snapshot?.capabilities?.modelSettings == true) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                TextButton(
                    onClick = { models = true },
                    enabled = enabled && online,
                    modifier = Modifier.weight(1f, false).testTag("new-thread-model"),
                ) {
                    Text(
                        settings?.let {
                            listOfNotNull(
                                    it.model,
                                    it.effort.ifBlank { null },
                                    it.contextWindow?.let(ModelList::windowLabel),
                                )
                                .joinToString(" · ")
                        } ?: "Default model",
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (settings != null)
                    TextButton(onClick = { onChoose(options.withModel(null)) }, enabled = enabled) {
                        Text("Use default")
                    }
            }
        }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(
                "New Git worktree",
                Modifier.weight(1f),
                style = MaterialTheme.typography.bodyMedium,
            )
            Switch(
                checked = options.createWorktree,
                onCheckedChange = { onChoose(options.copy(createWorktree = it, branch = "")) },
                enabled = enabled,
                modifier =
                    Modifier.testTag("new-thread-worktree").semantics {
                        contentDescription = "New Git worktree"
                    },
            )
        }
        if (options.createWorktree) {
            RiverPilotTextField(
                options.branch,
                { onChoose(options.copy(branch = it)) },
                "Branch (optional)",
                Modifier.fillMaxWidth().testTag("new-thread-branch"),
                enabled = enabled,
                maxLines = 1,
            )
        }
    }
    if (folder)
        FolderPicker(model.store, host, options.cwd, online, onDismiss = { folder = false }) { path
            ->
            onChoose(options.copy(cwd = path))
            folder = false
        }
    if (models)
        ModelPicker(model, host.id, null, settings, onDismiss = { models = false }) { picked ->
            onChoose(options.withModel(picked))
            true
        }
}

/** Keep recency within each group, but put exact folder names ahead of path matches. */
internal fun recentFolderMatches(recent: List<String>, query: String): List<String> {
    val term = query.trim()
    if (term.isEmpty()) return recent.take(12)
    val (exact, other) =
        recent
            .filter { it.contains(term, ignoreCase = true) }
            .partition {
                it.trimEnd('/', '\\')
                    .substringAfterLast('/')
                    .substringAfterLast('\\')
                    .equals(term, ignoreCase = true)
            }
    return exact + other
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun FolderPicker(
    store: ThreadStore,
    host: HostState,
    initial: String?,
    online: Boolean,
    onDismiss: () -> Unit,
    onChoose: (String?) -> Unit,
) {
    var path by remember { mutableStateOf(initial) }
    var attempt by remember { mutableIntStateOf(0) }
    var folder by remember(path, attempt, online) { mutableStateOf<RemoteFolder?>(null) }
    var failed by remember(path, attempt, online) { mutableStateOf(false) }
    var query by remember(host.id) { mutableStateOf("") }
    var recent by remember(host.id) { mutableStateOf<List<String>>(emptyList()) }
    val matches = remember(recent, query) { recentFolderMatches(recent, query) }
    // Take one list per picker session, including the first snapshot on a cold connection.
    LaunchedEffect(host.id, host.snapshot != null) {
        recent =
            withContext(Dispatchers.Default) {
                host.snapshot
                    ?.threads
                    .orEmpty()
                    .sortedByDescending { it.lastUsedAt }
                    .map { it.cwd }
                    .filter { it.isNotBlank() }
                    .distinct()
            }
    }
    LaunchedEffect(host.id, path, attempt, online) {
        if (!online) return@LaunchedEffect
        try {
            folder = store.listFolder(host.id, path)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            failed = true
        }
    }
    val current = folder
    val list = rememberLazyListState()
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState =
            rememberBottomSheetState(
                SheetValue.Hidden,
                setOf(SheetValue.Hidden, SheetValue.Expanded),
            ),
    ) {
        Column(
            Modifier.fillMaxWidth().imePadding().padding(horizontal = RiverPilotMetrics.pageMargin),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Folder", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                TextButton(onClick = onDismiss) { Text("Cancel") }
                if (query.isBlank()) {
                    TextButton(
                        enabled = current != null,
                        onClick = { current?.let { onChoose(it.path) } },
                    ) {
                        Text("Use this folder")
                    }
                }
            }
            RiverPilotTextField(
                query,
                {
                    query = it
                    list.requestScrollToItem(0)
                },
                stringResource(R.string.folder_search_recent),
                Modifier.fillMaxWidth().testTag("recent-folder-search"),
            )
            LazyColumn(
                Modifier.fillMaxWidth().heightIn(max = 400.dp),
                state = list,
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (query.isNotBlank()) {
                    if (matches.isEmpty()) item { Text(stringResource(R.string.folder_no_matches)) }
                    items(matches) { used ->
                        TextButton(onClick = { onChoose(used) }) { Text(used) }
                    }
                    return@LazyColumn
                }
                item { TextButton(onClick = { onChoose(null) }) { Text("Use default folder") } }
                if (current != null) {
                    item { Text(current.path) }
                    current.parent?.let { parent ->
                        item { TextButton(onClick = { path = parent }) { Text("Up one folder") } }
                    }
                    items(current.entries) { entry ->
                        TextButton(onClick = { path = entry.path }) {
                            Text(if (entry.isGitRepo) "${entry.name} · Git" else entry.name)
                        }
                    }
                } else if (failed)
                    item {
                        Text(
                            "Couldn’t list this folder. Check the path or update River Pilot on this computer."
                        )
                        TextButton(onClick = { attempt++ }) { Text("Try again") }
                        if (path != null)
                            TextButton(onClick = { path = null }) { Text("Browse default folder") }
                    }
                else if (online) item { Text("Loading folders…") }
                if (recent.isNotEmpty())
                    item { Text("Recent folders", style = MaterialTheme.typography.titleSmall) }
                items(matches) { used -> TextButton(onClick = { onChoose(used) }) { Text(used) } }
            }
        }
    }
}

@Composable
internal fun QueuedStart(row: QueuedThread, computer: String, busy: Boolean, starts: ThreadStarts) {
    val start = row.start
    Column(Modifier.testTag("queued-thread-${start.id}")) {
        Text(
            start.prompt.ifBlank { start.attachments.joinToString { it.name } },
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        val status =
            when {
                busy -> "Updating…"
                row.failed -> "Not confirmed · Retry or discard"
                else -> "Waiting for connection"
            }
        Text("$computer · $status", style = MaterialTheme.typography.bodySmall)
        Row {
            TextButton(enabled = !busy, onClick = { starts.retry(start.id) }) { Text("Retry") }
            TextButton(enabled = !busy, onClick = { starts.discard(start.id) }) { Text("Discard") }
        }
    }
}
