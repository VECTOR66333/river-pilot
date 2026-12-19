package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.Action
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.cleanHostDisplayName
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.DateTimeParseException
import java.time.temporal.ChronoUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val PAGE_SIZE = 50

internal data class ArchivedThread(val key: ThreadKey, val title: String, val used: Instant?)

/** The compact snapshot omits dates for idle retired threads. Never infer one from sync time. */
internal fun retiredIndex(hosts: List<HostState>): List<ArchivedThread> =
    buildList {
            for (host in hosts) {
                val snapshot = host.snapshot ?: continue
                val full = snapshot.threads.associateBy { it.id }
                for (thread in full.values) {
                    if (thread.placement != Placement.Retired) continue
                    val used =
                        try {
                            thread.lastUsedAt?.let(Instant::parse)
                        } catch (_: DateTimeParseException) {
                            null
                        }
                    add(ArchivedThread(ThreadKey(host.id, thread.id), thread.title, used))
                }
                for ((id, title) in snapshot.retiredTitles.orEmpty()) {
                    if (id !in full) add(ArchivedThread(ThreadKey(host.id, id), title, null))
                }
            }
        }
        .sortedWith(
            compareByDescending<ArchivedThread> { it.used }
                .thenBy { it.title }
                .thenBy { it.key.host }
                .thenBy { it.key.thread }
        )

private fun HostState.canRestore(key: ThreadKey) =
    id == key.host &&
        hasCurrentSnapshot &&
        snapshot?.capabilities?.placementEdits == true &&
        thread(key.thread)?.placement == Placement.Retired

@Composable
internal fun RetiredThreads(
    model: AppModel,
    hosts: List<HostState>,
    bottomClearance: Dp,
    onShowActive: () -> Unit,
    onPeek: (ThreadKey) -> Unit,
    onRename: (ThreadKey) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val restoring = remember { mutableStateMapOf<ThreadKey, Boolean>() }
    fun restore(key: ThreadKey) {
        if (restoring[key] == true || model.store.host(key.host)?.canRestore(key) != true) return
        restoring[key] = true
        scope.launch {
            try {
                val sent =
                    model.store.act(key.host, Action.SetPlacement(key.thread, Placement.Active))
                if (sent) restoring.remove(key) else restoring[key] = false
            } finally {
                // A reply or a disconnect can beat the change event.
                if (model.store.host(key.host)?.canRestore(key) == true)
                    model.store.resync(key.host)
            }
        }
    }
    val owners = remember(hosts) { hosts.associateBy { it.id } }
    var limit by rememberSaveable { mutableIntStateOf(PAGE_SIZE) }
    var index by remember(owners.keys) { mutableStateOf<List<ArchivedThread>?>(null) }
    // Keep the previous page visible while a new snapshot is sorted. Messages don't reorder it.
    LaunchedEffect(hosts.map { it.id to (it.snapshot?.threads to it.snapshot?.retiredTitles) }) {
        index = withContext(Dispatchers.Default) { retiredIndex(hosts) }
    }
    var query by rememberSaveable { mutableStateOf("") }
    var matches by remember(owners.keys) { mutableStateOf<List<ArchivedThread>?>(null) }
    LaunchedEffect(index, query) {
        val titles = index ?: return@LaunchedEffect
        val term = query.trim()
        matches =
            if (term.isEmpty()) titles
            else
                withContext(Dispatchers.Default) {
                    titles.filter { it.title.contains(term, ignoreCase = true) }
                }
    }
    val groups =
        remember(matches, limit) {
            val recent = Instant.now().minus(7, ChronoUnit.DAYS)
            val month = DateTimeFormatter.ofPattern("MMMM yyyy").withZone(ZoneId.systemDefault())
            matches.orEmpty().take(limit).groupBy {
                when {
                    it.used == null -> "Earlier"
                    it.used >= recent -> "Last 7 days"
                    else -> month.format(it.used)
                }
            }
        }
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val connections by model.store.hostConnections.collectAsStateWithLifecycle()
    val statuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val moves by model.store.placementUndo.moves.collectAsStateWithLifecycle()
    Refreshable(onRefresh = { hosts.forEach { model.store.resync(it.id) } }) {
        LazyColumn(
            Modifier.fillMaxSize().testTag("thread-list"),
            contentPadding =
                PaddingValues(
                    start = RiverPilotMetrics.pageMargin,
                    end = RiverPilotMetrics.pageMargin,
                    bottom = bottomClearance,
                ),
        ) {
            item {
                PlacementHeading(R.string.sidebar_retired, onShowActive)
                RiverPilotTextField(
                    value = query,
                    onValueChange = {
                        query = it
                        limit = PAGE_SIZE
                    },
                    placeholder = "Search retired threads",
                    filled = true,
                    modifier =
                        Modifier.fillMaxWidth().padding(top = 12.dp).testTag("archive-search"),
                )
                if (groups.isEmpty()) {
                    Unavailable(
                        when {
                            matches == null || hosts.any { it.syncing } -> "Loading threads…"
                            query.isNotBlank() && !index.isNullOrEmpty() -> "No matches"
                            hosts.none { it.hasCurrentSnapshot } -> "Retired threads unavailable"
                            else -> "No retired threads"
                        }
                    )
                }
            }
            for ((heading, entries) in groups) {
                item {
                    Text(
                        heading,
                        Modifier.padding(vertical = 12.dp).semantics { heading() },
                        color = RiverPilotPalette.muted,
                        style = MaterialTheme.typography.titleSmall,
                    )
                }
                items(entries, key = { "archive/${it.key.host}/${it.key.thread}" }) { entry ->
                    val key = entry.key
                    val host = owners.getValue(key.host)
                    val online = isHostConnected(host, connection, connections, statuses)
                    val chosen = model.route == key
                    val waiting = host.snapshot?.waitingByThread?.get(key.thread) ?: 0
                    val label =
                        if (waiting > 0)
                            pluralStringResource(R.plurals.threads_waiting, waiting, waiting)
                        else null
                    Column(
                        Modifier.fillMaxWidth()
                            .background(
                                if (chosen) RiverPilotPalette.ink.copy(alpha = 0.08f)
                                else RiverPilotPalette.card
                            )
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Column(
                                Modifier.weight(1f)
                                    .clickable { model.selectThread(key) }
                                    .semantics {
                                        selected = chosen
                                        if (label != null) stateDescription = label
                                    }
                                    .testTag("thread-${key.thread}")
                                    .padding(12.dp)
                            ) {
                                Text(
                                    entry.title.ifBlank { "Untitled" },
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                val name =
                                    cleanHostDisplayName(host.name)
                                        ?: cleanHostDisplayName(model.pairingFor(host.id)?.hostName)
                                        ?: "Computer"
                                Text(
                                    when {
                                        host.hubCopy -> "$name · Hub copy"
                                        online -> name
                                        else -> "$name · Offline"
                                    },
                                    style = MaterialTheme.typography.bodySmall,
                                    color = RiverPilotPalette.muted,
                                )
                            }
                            ThreadBadges(pr = null, waiting = waiting)
                            if (
                                online &&
                                    host.canRestore(key) &&
                                    moves.none { it.key == key && (it.pending || it.undoing) }
                            ) {
                                TextButton(
                                    enabled = restoring[key] != true,
                                    onClick = { restore(key) },
                                    modifier = Modifier.testTag("restore-${key.thread}"),
                                ) {
                                    Text(if (restoring[key] == true) "Restoring…" else "Restore")
                                }
                            }
                            Box {
                                var menu by remember(key) { mutableStateOf(false) }
                                IconButton(onClick = { menu = true }) {
                                    Icon(
                                        Icons.Filled.MoreVert,
                                        stringResource(R.string.thread_archive_options, entry.title),
                                    )
                                }
                                DropdownMenu(menu, onDismissRequest = { menu = false }) {
                                    DropdownMenuItem(
                                        text = {
                                            Text(stringResource(R.string.thread_peek_latest))
                                        },
                                        onClick = {
                                            menu = false
                                            onPeek(key)
                                        },
                                    )
                                    if (online && host.canRenameThread(key.thread)) {
                                        RenameThreadMenuItem {
                                            menu = false
                                            onRename(key)
                                        }
                                    }
                                }
                            }
                        }
                        if (restoring[key] == false)
                            Text(
                                "Couldn’t restore this thread. Try again.",
                                Modifier.padding(12.dp),
                                style = MaterialTheme.typography.bodySmall,
                            )
                    }
                }
            }
            if (matches.orEmpty().size > limit)
                item { TextButton(onClick = { limit += PAGE_SIZE }) { Text("Load more") } }
        }
    }
}
