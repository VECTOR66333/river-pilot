package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.Action
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.PairingConnectionStatus
import ai.river.pilot.kit.NewThreadOptions
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.PlacementConfirmation
import ai.river.pilot.kit.PlacementUndo
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadGrouping
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.MarkShape
import ai.river.pilot.kit.MarkTone
import ai.river.pilot.kit.ThreadMark
import ai.river.pilot.kit.ThreadRow
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.ThreadTriage
import ai.river.pilot.kit.ThreadWait
import ai.river.pilot.kit.cleanHostDisplayName
import ai.river.pilot.kit.WarpSection
import ai.river.pilot.kit.placementActions
import ai.river.pilot.kit.placementConfirmation
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.AnchoredDraggableState
import androidx.compose.foundation.gestures.DraggableAnchors
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.anchoredDraggable
import androidx.compose.foundation.gestures.animateTo
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Add
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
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
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.time.Instant
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Refreshable(onRefresh: () -> Unit, content: @Composable () -> Unit) {
    PullToRefreshBox(isRefreshing = false, onRefresh = onRefresh, modifier = Modifier.fillMaxSize()) { content() }
}

internal sealed interface SyncBannerState {
    enum class Kind { Syncing, Connecting, Offline }
    val isBusy: Boolean get() = this is Syncing || this is Connecting || (this is HostStatus && kind != Kind.Offline)
    data object Syncing : SyncBannerState
    data object Connecting : SyncBannerState
    data class SyncError(val hostId: String?, val hostName: String? = null, val count: Int = 1) : SyncBannerState
    data class HostStatus(val kind: Kind, val hostName: String?, val count: Int) : SyncBannerState
}

internal sealed interface ThreadListEmptyState {
    data object Syncing : ThreadListEmptyState
    data object Connecting : ThreadListEmptyState
    data class Unavailable(val retryHostId: String?) : ThreadListEmptyState
    data class Offline(val retryHostId: String?) : ThreadListEmptyState
    data object Empty : ThreadListEmptyState
}

/**
 * Whether `hostId`'s `Connecting` state comes solely from automatic background retries rather than
 * an initial connect or an explicit user/foreground reconnect. Proxied computers have no direct
 * slot entry, so once their hub drops from `hostConnections` they fall back to the aggregate
 * connection and inherit retrying from the active pairing slots.
 */
private fun isBackgroundRetrying(
    hostId: String?,
    hostConnections: Map<String, ConnectionState>,
    pairingStatuses: Map<String, PairingConnectionStatus>,
): Boolean {
    hostId?.let { id ->
        pairingStatuses[id]?.let { return it.retrying }
        if (hostConnections[id] != null) return false
    }
    val connecting = pairingStatuses.values.filter { it.state == ConnectionState.Connecting }
    return if (connecting.isNotEmpty()) connecting.all { it.retrying }
    else pairingStatuses.isNotEmpty() && pairingStatuses.values.all { it.retrying }
}

/** Never claims "No threads" while the host has no snapshot and is connecting, syncing, or offline. */
internal fun resolveThreadListEmptyState(
    hosts: List<HostState>,
    connection: ConnectionState,
    hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(),
    hasPairings: Boolean = false,
    fallbackHostId: String? = null,
): ThreadListEmptyState {
    if (hosts.isEmpty()) {
        val state =
            fallbackHostId?.let { effectiveHostConnection(it, connection, hostConnections, pairingStatuses) }
                ?: connection
        val retrying = isBackgroundRetrying(fallbackHostId, hostConnections, pairingStatuses)
        return when {
            state == ConnectionState.Connecting && !retrying -> ThreadListEmptyState.Connecting
            hasPairings || state is ConnectionState.Offline -> ThreadListEmptyState.Offline(fallbackHostId)
            else -> ThreadListEmptyState.Empty
        }
    }
    if (hosts.any { isHostSyncing(it, connection, hostConnections, pairingStatuses) }) return ThreadListEmptyState.Syncing
    if (hosts.any { it.snapshot == null && it.error == null && effectiveHostConnection(it.id, connection, hostConnections, pairingStatuses) == ConnectionState.Connecting && !isBackgroundRetrying(it.id, hostConnections, pairingStatuses) }) {
        return ThreadListEmptyState.Connecting
    }
    val anySnapshot = hosts.any { it.snapshot != null && it.error == null }
    val errored = hosts.filter { it.error != null }
    return when {
        !anySnapshot && errored.isNotEmpty() -> ThreadListEmptyState.Unavailable(errored.singleOrNull()?.id)
        !anySnapshot -> ThreadListEmptyState.Offline(hosts.singleOrNull()?.id)
        else -> ThreadListEmptyState.Empty
    }
}

internal fun resolveThreadListEmptyState(
    host: HostState?, connection: ConnectionState, hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(), hasPairings: Boolean = false, fallbackHostId: String? = null,
): ThreadListEmptyState = resolveThreadListEmptyState(listOfNotNull(host), connection, hostConnections, pairingStatuses, hasPairings, fallbackHostId)

/** Resolves the top sync banner, suppressing it when the empty state already shows sync/connect status. */
internal fun resolveSyncBannerState(
    hosts: List<HostState>,
    connection: ConnectionState,
    hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(),
    hasRows: Boolean,
    emptyState: ThreadListEmptyState,
): SyncBannerState? {
    if (hosts.isEmpty() || (!hasRows && emptyState != ThreadListEmptyState.Empty)) return null
    val multi = hosts.size > 1
    val syncing = hosts.filter { isHostSyncing(it, connection, hostConnections, pairingStatuses) }
    if (syncing.isNotEmpty()) return if (!multi) SyncBannerState.Syncing else SyncBannerState.HostStatus(SyncBannerState.Kind.Syncing, cleanHostDisplayName(syncing.singleOrNull()?.name), syncing.size)
    val connecting = hosts.filter { !it.online && it.error == null && effectiveHostConnection(it.id, connection, hostConnections, pairingStatuses) == ConnectionState.Connecting && !isBackgroundRetrying(it.id, hostConnections, pairingStatuses) }
    if (connecting.isNotEmpty()) return if (!multi) SyncBannerState.Connecting else SyncBannerState.HostStatus(SyncBannerState.Kind.Connecting, cleanHostDisplayName(connecting.singleOrNull()?.name), connecting.size)
    val errored = hosts.filter { it.error != null }
    if (errored.isNotEmpty()) return if (!multi) SyncBannerState.SyncError(errored[0].id) else SyncBannerState.SyncError(errored.singleOrNull()?.id, cleanHostDisplayName(errored.singleOrNull()?.name), errored.size)
    if (multi) {
        val offline = hosts.filter { !it.online || effectiveHostConnection(it.id, connection, hostConnections, pairingStatuses) != ConnectionState.Open }
        if (offline.isNotEmpty() && (hasRows || offline.size < hosts.size)) return SyncBannerState.HostStatus(SyncBannerState.Kind.Offline, cleanHostDisplayName(offline.singleOrNull()?.name), offline.size)
    }
    return null
}

internal fun resolveSyncBannerState(
    host: HostState?, connection: ConnectionState, hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(), hasRows: Boolean, emptyState: ThreadListEmptyState,
): SyncBannerState? = resolveSyncBannerState(listOfNotNull(host), connection, hostConnections, pairingStatuses, hasRows, emptyState)

@Composable
internal fun ThreadListSyncBanner(state: SyncBannerState, onRetry: ((String?) -> Unit)? = null) {
    val text = when (state) {
        SyncBannerState.Syncing -> stringResource(R.string.sync_banner_syncing)
        SyncBannerState.Connecting -> stringResource(R.string.sync_banner_connecting)
        is SyncBannerState.SyncError -> when {
            state.count > 1 -> pluralStringResource(R.plurals.sync_banner_error_many, state.count, state.count)
            state.hostName != null -> stringResource(R.string.sync_banner_error_host, state.hostName)
            else -> stringResource(R.string.sync_banner_error)
        }
        is SyncBannerState.HostStatus -> when (state.kind) {
            SyncBannerState.Kind.Syncing -> if (state.count > 1 || state.hostName == null) pluralStringResource(R.plurals.sync_banner_syncing_many, state.count, state.count) else stringResource(R.string.sync_banner_syncing_host, state.hostName)
            SyncBannerState.Kind.Connecting -> if (state.count > 1 || state.hostName == null) pluralStringResource(R.plurals.sync_banner_connecting_many, state.count, state.count) else stringResource(R.string.sync_banner_connecting_host, state.hostName)
            SyncBannerState.Kind.Offline -> if (state.count > 1 || state.hostName == null) pluralStringResource(R.plurals.sync_banner_many_offline, state.count, state.count) else stringResource(R.string.sync_banner_host_offline, state.hostName)
        }
    }
    val isError = state is SyncBannerState.SyncError
    Surface(
        modifier = Modifier.fillMaxWidth().padding(bottom = 10.dp).testTag("sync-banner")
            .semantics { liveRegion = LiveRegionMode.Polite },
        color = RiverPilotPalette.card,
        contentColor = if (isError) MaterialTheme.colorScheme.error else RiverPilotPalette.primaryText,
        shape = RoundedCornerShape(14.dp),
        border = BorderStroke(0.5.dp, RiverPilotPalette.border),
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            if (state.isBusy) {
                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp, color = RiverPilotPalette.ink)
            }
            Text(
                text, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.Medium,
                color = if (isError) MaterialTheme.colorScheme.error else RiverPilotPalette.muted,
                maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
            if (state is SyncBannerState.SyncError && onRetry != null) {
                TextButton(onClick = { onRetry(state.hostId) }, modifier = Modifier.testTag("sync-banner-retry")) {
                    Text("Retry")
                }
            }
        }
    }
}

@Composable
internal fun PlacementHeading(label: Int, onShowActive: () -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(label), Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleMedium)
        TextButton(onClick = onShowActive, modifier = Modifier.testTag("show-active")) { Text(stringResource(R.string.sidebar_show_active)) }
    }
}

/** The sidebar can include known computers without a current snapshot. */
internal data class ThreadComputers(
    val hosts: List<HostState>,
    val entries: List<HostState>,
    val selected: String,
    val pairedNames: Map<String, String>,
    val connection: ConnectionState,
    val hostConnections: Map<String, ConnectionState>,
    val pairingStatuses: Map<String, PairingConnectionStatus>,
    val silentSince: Map<String, String> = emptyMap(),
) {
    val unified = ThreadGrouping.isAllHosts(selected)
    val shown = if (unified) entries else entries.filter { it.id == selected }
    val liveHosts = hosts.mapNotNullTo(mutableSetOf()) { host ->
        host.id.takeIf { !host.hubCopy && isHostConnected(host, connection, hostConnections, pairingStatuses) }
    }
}

@Composable
internal fun rememberThreadComputers(model: AppModel): ThreadComputers {
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
    val statuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val names = remember(model.pairings) { model.pairings.associate { it.hostId to it.hostName } }
    val entries = remember(hosts, model.pairings) { model.knownComputerEntries(hosts) }
    val selected = model.orderingHost
    val silence by model.store.silentSince.collectAsStateWithLifecycle()
    return remember(hosts, entries, selected, names, connection, hostConnections, statuses, silence) {
        ThreadComputers(hosts, entries, selected, names, connection, hostConnections, statuses, silence)
    }
}

internal class ThreadRowActions(
    val selected: () -> ThreadKey?,
    val open: (ThreadKey) -> Unit,
    val peek: (ThreadKey) -> Unit,
    val rename: (ThreadKey) -> Unit,
    val notifications: (ThreadKey) -> ThreadNotificationOptions?,
)

@Composable
fun ThreadListScreen(
    model: AppModel,
    placement: Placement,
    bottomClearance: Dp,
    notices: SnackbarHostState? = null,
    onShowActive: () -> Unit,
) {
    val computers = rememberThreadComputers(model)
    val hosts = computers.hosts
    val selected = computers.selected
    var peek by remember(selected, placement) { mutableStateOf<ThreadKey?>(null) }
    var renaming by remember(selected, placement) { mutableStateOf<ThreadKey?>(null) }
    peek?.let { key ->
        // A split detail already retains its transcript. Dismissing Peek must not release it.
        if (model.route != key) RetainInboxTranscript(model.store, key)
        InboxPeek(model, key, onClose = { peek = null })
    }
    renaming?.let { key -> RenameThreadDialog(model.store, key) { renaming = null } }
    val rows = remember(model, selected, placement) {
        ThreadRowActions({ model.route }, model::selectThread, { peek = it }, { renaming = it }, model.alerts::options)
    }
    val moves by model.store.placementUndo.moves.collectAsStateWithLifecycle()
    val busy = remember(moves) { moves.filter { it.pending || it.undoing }.mapTo(HashSet()) { it.key } }
    val boards by model.dashboard.snapshots.collectAsStateWithLifecycle()
    val errors by model.dashboard.errors.collectAsStateWithLifecycle()
    val pullRequests = remember(hosts, boards, errors) { openThreadPRs(model.dashboard.pullRequests(model.store), errors.keys) }
    if (placement == Placement.Retired) {
        RetiredThreads(model, computers, bottomClearance, onShowActive, rows, busy, pullRequests)
        return
    }
    val preferredHostId = remember(hosts, model.pairings) { model.unifiedOrderingHost(hosts) }
    val pairedNames = computers.pairedNames
    var startHost by rememberSaveable { mutableStateOf<String?>(null) }
    var startWarp by rememberSaveable { mutableStateOf<String?>(null) }
    var arrangingHostId by rememberSaveable(selected, placement) { mutableStateOf<String?>(null) }
    var renameWarpId by rememberSaveable(selected, placement) { mutableStateOf<String?>(null) }
    var confirmingMove by remember(selected, placement) { mutableStateOf<Pair<String, PlacementConfirmation>?>(null) }
    val scope = rememberCoroutineScope()
    ThreadListContent(
        computers, placement, bottomClearance, rows, preferredHostId, pullRequests, busy,
        collapsed = model.collapsedWarps,
        foldIdle = placement == Placement.Active && model.foldIdleThreads,
        onShowActive = onShowActive,
        onRefresh = model.store::resync,
        onReconnect = { model.reconnect(it); model.store.resync(it) },
        onToggle = model::toggleWarp,
        onStart = { host, warp -> startHost = host; startWarp = warp },
        onArrange = { host, warp -> arrangingHostId = host; renameWarpId = warp },
        onAction = { host, action -> scope.launch { model.store.act(host, action) } },
        onSetPlacement = { row, target, reversible ->
            if (target != Placement.Active && reversible) {
                model.store.placementUndo.place(row.key, row.thread.placement, target, model::hasUnsentWork)
            } else if (target != Placement.Active) {
                placementConfirmation(row.thread, target, hosts, row.hostId)?.let {
                    confirmingMove = row.hostId to it
                }
            } else {
                scope.launch {
                    try {
                        model.store.performAction(row.hostId, Action.SetPlacement(row.thread.id, target))
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (failure: Exception) {
                        notices?.showSnackbar(failure.message ?: "Could not update thread placement.")
                    }
                }
            }
        },
        savedDrafts = {
            val drafts by model.recoveredDrafts.collectAsStateWithLifecycle()
            if (drafts.isNotEmpty()) {
                TextButton(
                    onClick = { model.showSettings = true },
                    modifier = Modifier.padding(horizontal = listInset).testTag("open-saved-drafts"),
                ) { Text(stringResource(R.string.draft_saved_drafts)) }
            }
        },
    )
    startHost?.let { id ->
        NewMessageSheet(model, NewThreadOptions(id, startWarp)) { startHost = null; startWarp = null }
    }
    arrangingHostId?.let { targetHostId ->
        if (hosts.firstOrNull { it.id == targetHostId }?.snapshot?.capabilities?.warpEdits == true) {
            val hostSections = remember(hosts, targetHostId, placement, pairedNames) {
                ThreadTriage.arrangeSections(ThreadTriage.sections(hosts, targetHostId, placement, pairedHostNames = pairedNames))
            }
            ArrangeWarpsSheet(model, targetHostId, placement, hostSections, renameWarpId) {
                arrangingHostId = null
                renameWarpId = null
            }
        }
    }
    confirmingMove?.let { (hostId, confirmation) ->
        PlacementConfirmDialog(
            confirmation = confirmation,
            thread = hosts.firstOrNull { it.id == hostId }?.snapshot?.threads?.firstOrNull { it.id == confirmation.thread.id } ?: confirmation.thread,
            onDismiss = { confirmingMove = null },
            onConfirm = {
                val rootKey = ThreadKey(hostId, confirmation.thread.id)
                if (model.store.host(hostId)?.snapshot?.capabilities?.placementUndo == true) {
                    model.store.placementUndo.place(rootKey, confirmation.thread.placement, confirmation.target, model::hasUnsentWork)
                    return@PlacementConfirmDialog
                }
                if (confirmation.target == Placement.Retired) {
                    if (model.hasUnsentWork(listOf(rootKey))) {
                        throw IllegalStateException(PlacementUndo.UNSENT_WORK)
                    }
                    val descendants = confirmation.familyKeys - rootKey
                    if (descendants.isNotEmpty() && model.hasUnsentWork(descendants)) {
                        throw IllegalStateException(
                            "A subthread has an unsent message or draft. Send, copy, or clear it before retiring this thread."
                        )
                    }
                }
                model.store.performAction(hostId, Action.SetPlacement(confirmation.thread.id, confirmation.target))
            },
        )
    }
}

@Composable
internal fun ThreadListContent(
    computers: ThreadComputers,
    placement: Placement,
    bottomClearance: Dp,
    rows: ThreadRowActions,
    preferredHostId: String?,
    pullRequests: Map<ThreadKey, List<DashboardPR>>,
    busy: Set<ThreadKey>,
    collapsed: Set<String>,
    foldIdle: Boolean,
    onShowActive: () -> Unit,
    onRefresh: (String?) -> Unit,
    onReconnect: (String?) -> Unit,
    onToggle: (String) -> Unit,
    onStart: (String, String?) -> Unit,
    onArrange: (String, String?) -> Unit,
    onAction: (String, Action) -> Unit,
    onSetPlacement: (ThreadRow, Placement, Boolean) -> Unit,
    savedDrafts: @Composable () -> Unit = {},
    initialRowMenu: ThreadKey? = null,
    initialWarpMenu: String? = null,
) {
    val (hosts, _, selected, pairedNames, connection, hostConnections, pairingStatuses) = computers
    val unified = computers.unified
    val shownHosts = computers.shown
    val host = if (unified) null else shownHosts.firstOrNull()
    val fallbackHostId = selected.takeIf { !unified && it in pairedNames } ?: pairedNames.keys.firstOrNull()
    val sections = remember(hosts, selected, preferredHostId, placement, pairedNames, computers.liveHosts) {
        if (unified) ThreadTriage.sections(hosts, null, placement, preferredHostId, pairedNames, computers.liveHosts)
        else host?.let { ThreadTriage.sections(hosts, it.id, placement, pairedHostNames = pairedNames, liveHosts = computers.liveHosts) }.orEmpty()
    }
    val showHost = remember(sections) { sections.asSequence().flatMap { it.rows.asSequence() }.map { it.hostId }.toSet().size > 1 }
    val expanded = remember(selected, placement) { mutableStateMapOf<String, Boolean>() }
    var expandedVersion by remember(selected, placement) { mutableIntStateOf(0) }
    val folds = remember(sections, foldIdle, expandedVersion) {
        val now = Instant.now()
        sections.associate { it.id to ThreadTriage.fold(it.rows, expanded[it.id] == true, now, foldIdle = foldIdle) }
    }
    val owners = remember(hosts) { hosts.associateBy { it.id } }
    val liveHosts = computers.liveHosts
    val fullRowIds = remember(hosts) { hosts.associate { h -> h.id to h.snapshot?.threads.orEmpty().mapTo(HashSet()) { it.id } } }
    val rowTextInset = listInset + with(LocalDensity.current) { 16.sp.toDp() } + rowGap
    val emptyState = remember(shownHosts, connection, hostConnections, pairingStatuses, pairedNames.isNotEmpty(), fallbackHostId) {
        resolveThreadListEmptyState(shownHosts, connection, hostConnections, pairingStatuses, pairedNames.isNotEmpty(), fallbackHostId)
    }
    val syncBanner = remember(shownHosts, connection, hostConnections, pairingStatuses, sections.isNotEmpty(), emptyState) {
        resolveSyncBannerState(shownHosts, connection, hostConnections, pairingStatuses, sections.isNotEmpty(), emptyState)
    }
    Refreshable(onRefresh = { onRefresh(host?.id) }) {
        LazyColumn(Modifier.fillMaxSize().testTag("thread-list"), contentPadding = PaddingValues(bottom = bottomClearance)) {
            if (placement == Placement.Backlog) item(key = "placement") {
                Box(Modifier.padding(horizontal = listInset)) { PlacementHeading(R.string.sidebar_backlog, onShowActive) }
            }
            if (placement == Placement.Active) item(key = "saved-drafts") { savedDrafts() }
            if (syncBanner != null) item(key = "sync") {
                Box(Modifier.padding(horizontal = listInset)) {
                    ThreadListSyncBanner(syncBanner, onRefresh)
                }
            }
            if (sections.isEmpty()) {
                item {
                    when (val state = emptyState) {
                        ThreadListEmptyState.Syncing ->
                            Unavailable(stringResource(R.string.threads_syncing), Modifier.testTag("threads-loading"))
                        ThreadListEmptyState.Connecting ->
                            Unavailable(stringResource(R.string.threads_connecting), Modifier.testTag("threads-loading"))
                        is ThreadListEmptyState.Unavailable ->
                            Unavailable("Threads unavailable", Modifier.testTag("threads-unavailable"), "Try loading this sidebar again.") {
                                Button(onClick = { onRefresh(state.retryHostId) }, modifier = Modifier.testTag("threads-retry")) { Text("Retry") }
                            }
                        is ThreadListEmptyState.Offline ->
                            Unavailable(stringResource(if (shownHosts.size > 1) R.string.threads_offline_many else R.string.threads_offline), Modifier.testTag("threads-unavailable"), stringResource(R.string.threads_offline_detail)) {
                                Button(onClick = { onReconnect(state.retryHostId) }, modifier = Modifier.testTag("threads-retry")) { Text("Retry") }
                            }
                        ThreadListEmptyState.Empty ->
                            if (placement == Placement.Backlog) {
                                Unavailable(
                                    stringResource(R.string.thread_backlog_empty),
                                    Modifier.testTag("threads-empty"),
                                    stringResource(R.string.thread_backlog_help),
                                )
                            } else {
                                Unavailable("No threads", Modifier.testTag("threads-empty"), "Threads in this placement appear here.")
                            }
                    }
                }
            } else {
                for (section in sections) {
                    val fold = folds.getValue(section.id)
                    if (fold.members.isEmpty()) continue
                    val project = section.warpId != null
                    val closed = project && section.id in collapsed
                    item(key = "space/${section.id}") { Spacer(Modifier.height(12.dp)) }
                    if (project) item(key = section.id) {
                        val editor = owners[section.hostId]
                        val available = editor != null && editor.hasCurrentSnapshot && isHostConnected(editor, connection, hostConnections, pairingStatuses)
                        val capabilities = editor?.snapshot?.capabilities
                        // A linked computer can supply a warp name missing from the sidebar owner.
                        val ownsWarp = available && editor.warps.any { it.id == section.warpId }
                        val canStart =
                            placement == Placement.Active &&
                                ownsWarp &&
                                capabilities?.newThreads == true
                        SectionSurface(section.color, first = true, last = closed, dividerStart = rowTextInset) {
                            ProjectHeader(
                                section, liveHosts = liveHosts, collapsed = closed, onToggle = { onToggle(section.id) },
                                needs = if (!closed) 0 else ThreadTriage.branchNeeds(section.rows, rows.selected()) { row ->
                                    owners[row.hostId]?.snapshot?.waitingByThread?.get(row.thread.id) ?: 0
                                },
                                canArrange = available && capabilities?.warpEdits == true,
                                onStart = if (canStart) ({ onStart(section.hostId, section.warpId) }) else null,
                                onRename = if (ownsWarp) ({ onArrange(section.hostId, section.warpId) }) else null,
                                initialMenu = initialWarpMenu == section.warpId,
                                arrange = { onArrange(section.hostId, null) },
                            )
                        }
                    }
                    if (closed) continue
                    itemsIndexed(fold.members, key = { _, member -> "${section.id}/${member.row.id}" }) { index, member ->
                        val row = member.row
                        val owner = owners[row.hostId]
                        val online = row.hostId in liveHosts
                        // Gate placement moves on having the owner's full thread row (which ThreadTriage.sections
                        // already merges into `row.thread`) so a sidebar-only stub lacking `persistent`/`delegate`
                        // can never bypass confirmation or pin rules.
                        val hasFullRow = row.thread.id in fullRowIds[row.hostId].orEmpty()
                        val capabilities = owner?.snapshot?.capabilities
                        val reversible = capabilities?.placementUndo == true
                        val canEditPlacement = online && hasFullRow && row.key !in busy && owner?.hasCurrentSnapshot == true &&
                            (reversible || capabilities?.placementEdits == true)
                        SectionSurface(
                            section.color, first = !project && index == 0,
                            last = index == fold.members.lastIndex && fold.quiet == 0,
                            dividerStart = rowTextInset + threadIndent(member.depth),
                        ) {
                            ThreadRowView(
                                row = row,
                                isSelected = rows.selected() == row.key,
                                initialMenu = initialRowMenu == row.key,
                                placement = placement,
                                silentSince = computers.silentSince[row.hostId],
                                connectionLabel = when {
                                    owner?.hubCopy == true -> stringResource(R.string.connection_hub_copy)
                                    online -> null
                                    owner == null && row.hostId !in pairedNames -> stringResource(R.string.conversation_host_not_paired_title)
                                    owner?.error != null -> stringResource(R.string.sync_banner_error)
                                    owner != null && isHostSyncing(owner, connection, hostConnections, pairingStatuses) -> stringResource(R.string.connection_syncing)
                                    effectiveHostConnection(row.hostId, connection, hostConnections, pairingStatuses) == ConnectionState.Connecting &&
                                        !isBackgroundRetrying(row.hostId, hostConnections, pairingStatuses) -> stringResource(R.string.connection_connecting)
                                    else -> stringResource(R.string.connection_offline)
                                },
                                pullRequests = pullRequests[row.key].orEmpty(),
                                waiting = owner?.snapshot?.waitingByThread?.get(row.thread.id) ?: 0,
                                waitingOn = owner?.snapshot?.waitingOn?.get(row.thread.id),
                                syncing = owner != null && isHostSyncing(owner, connection, hostConnections, pairingStatuses),
                                compact = project && fold.members.size > 4,
                                onPeek = { rows.peek(row.key) },
                                onNotifications = if (row.hostId in pairedNames) ({ rows.notifications(row.key) }) else null,
                                onRename = if (online && owner?.canRenameThread(row.thread.id) == true) ({ rows.rename(row.key) }) else null,
                                depth = member.depth,
                                showHost = showHost,
                                online = online,
                                canEditPlacement = canEditPlacement,
                                pendingApproval = reversible && row.thread.id in owner?.snapshot?.threadsWithApproval.orEmpty(),
                                onOpen = { rows.open(row.key) },
                                onAction = { onAction(row.hostId, it) },
                                onSetPlacement = { onSetPlacement(row, it, reversible) },
                            )
                        }
                    }
                    if (fold.quiet > 0) item(key = "fold/${section.id}") {
                        SectionSurface(section.color, first = false, last = true) {
                            TextButton(
                                onClick = { expanded[section.id] = expanded[section.id] != true; expandedVersion++ },
                                modifier = Modifier.testTag("fold-quiet-${section.id}"),
                            ) {
                                Text(if (expanded[section.id] == true) "Hide quiet threads" else "Show ${fold.quiet} quiet families")
                            }
                        }
                    }
                }
            }
        }
    }
}

private val listInset = 16.dp
private val rowGap = 10.dp
private fun threadIndent(depth: Int) = 22.dp * depth.coerceIn(0, 4)

/** Paint the lazy items as one inset card so long projects still compose only their visible rows. */
@Composable
private fun SectionSurface(
    color: Int?, first: Boolean, last: Boolean, dividerStart: Dp = listInset, content: @Composable () -> Unit,
) {
    val card = RiverPilotPalette.card
    val tint = color?.let { StatusColors.warp(it) }
    val fill = tint?.let { lerp(card, it, .08f) } ?: card
    val edge = tint?.copy(alpha = .32f) ?: RiverPilotPalette.border
    val radius = 18.dp
    val top = if (first) radius else 0.dp
    val foot = if (last) radius else 0.dp
    Surface(
        modifier = Modifier.fillMaxWidth().padding(horizontal = listInset).drawWithCache {
            // Extend shared ends past the clip, so adjacent lazy items don't double-stroke a seam.
            val r = radius.toPx()
            val stroke = Stroke(1.dp.toPx())
            val y = if (first) 0f else -r
            val height = size.height - y + if (last) 0f else r
            onDrawWithContent {
                drawContent()
                clipRect {
                    drawRoundRect(edge, Offset(stroke.width / 2, y + stroke.width / 2),
                        Size(size.width - stroke.width, height - stroke.width), CornerRadius(r), style = stroke)
                }
            }
        },
        color = fill, contentColor = RiverPilotPalette.primaryText,
        shape = RoundedCornerShape(topStart = top, topEnd = top, bottomStart = foot, bottomEnd = foot),
    ) {
        Box {
            content()
            if (!last) HorizontalDivider(
                Modifier.align(Alignment.BottomStart).padding(start = dividerStart, end = listInset),
                thickness = .5.dp, color = RiverPilotPalette.border,
            )
        }
    }
}

@Composable
internal fun ProjectHeader(
    section: WarpSection,
    canArrange: Boolean,
    liveHosts: Set<String>,
    collapsed: Boolean = false,
    needs: Int = 0,
    onToggle: () -> Unit,
    onStart: (() -> Unit)? = null,
    onRename: (() -> Unit)? = null,
    initialMenu: Boolean = false,
    arrange: () -> Unit,
) {
    val counts = remember(section.rows, liveHosts) {
        // Warp totals count turns, not every finer state a row can display.
        section.rows.asSequence().filter { it.thread.delegation != "finished" && it.thread.placement != Placement.Retired }
            .mapNotNull { row ->
                when (row.thread.status) {
                    ThreadStatus.Running -> ThreadMark.Running.takeIf { row.hostId in liveHosts }
                    ThreadStatus.Waiting -> ThreadMark.Waiting
                    else -> null
                }
            }.groupingBy { it }.eachCount()
    }
    val largeType = LocalDensity.current.fontScale > 1.3f || (needs > 0 && counts.size > 1)
    val ink = RiverPilotPalette.ink
    val titleColor = section.color?.let { lerp(ink, StatusColors.warp(it), .55f) } ?: ink
    Column(
        Modifier.fillMaxWidth().testTag("collapse-${section.warpId}")
            .semantics { stateDescription = if (collapsed) "Collapsed" else "Expanded" }
            .clickable(role = Role.Button, onClickLabel = if (collapsed) "Expand warp" else "Collapse warp", onClick = onToggle)
            .heightIn(min = RiverPilotMetrics.touchTarget)
            .padding(start = listInset, end = if (canArrange || onStart != null) 0.dp else listInset),
        verticalArrangement = Arrangement.Center,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(18.dp).graphicsLayer { rotationZ = if (collapsed) -90f else 0f }, tint = titleColor)
            Text(
                section.title, Modifier.weight(1f).semantics { heading() },
                style = MaterialTheme.typography.titleMedium, color = titleColor,
                maxLines = if (largeType) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis,
            )
            if (needs > 0) {
                val label = pluralStringResource(R.plurals.threads_waiting, needs, needs)
                Box(Modifier.semantics { contentDescription = label }) { ThreadBadges(null, needs) }
            }
            if (!largeType && counts.isNotEmpty()) ProjectCounts(counts)
            if (canArrange)
                Box {
                    var menu by remember(section.id, section.hostId) { mutableStateOf(initialMenu) }
                    IconButton(
                        onClick = { if (onRename == null) arrange() else menu = true },
                        modifier =
                            Modifier.size(RiverPilotMetrics.touchTarget)
                                .testTag("arrange-${section.warpId}"),
                    ) {
                        Icon(
                            Icons.Default.MoreVert,
                            stringResource(R.string.thread_warp_options, section.title),
                            Modifier.size(18.dp),
                            tint = RiverPilotPalette.muted,
                        )
                    }
                    DropdownMenu(menu, onDismissRequest = { menu = false }) {
                        if (onRename != null)
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.thread_warp_rename)) },
                                modifier = Modifier.testTag("warp-rename-${section.warpId}"),
                                onClick = {
                                    menu = false
                                    onRename()
                                },
                            )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.thread_warp_arrange)) },
                            onClick = {
                                menu = false
                                arrange()
                            },
                        )
                    }
                }
            if (onStart != null) IconButton(onClick = onStart, modifier = Modifier.size(RiverPilotMetrics.touchTarget).testTag("new-in-${section.warpId}")) {
                Icon(Icons.Default.Add, "New thread in ${section.title}", Modifier.size(20.dp), tint = RiverPilotPalette.muted)
            }
        }
        if (largeType && counts.isNotEmpty()) {
            ProjectCounts(counts, Modifier.padding(start = 26.dp, bottom = 8.dp))
        }
    }
}

@Composable
private fun ProjectCounts(counts: Map<ThreadMark, Int>, modifier: Modifier = Modifier) {
    FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        for (mark in ThreadMark.entries) {
            val count = counts[mark] ?: continue
            val description = stringResource(R.string.thread_mark_count, count, mark.localizedLabel())
            Row(
                Modifier.semantics(mergeDescendants = true) { contentDescription = description },
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                StateMark(mark, dimension = 13.sp)
                Text(count.toString(), style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
                    fontWeight = FontWeight.Medium, color = RiverPilotPalette.muted)
            }
        }
    }
}

internal fun placementLabel(target: Placement): String = when (target) {
    Placement.Active -> "Move to Active"
    Placement.Backlog -> "Move to Backlog"
    Placement.Retired -> "Retire"
}

@Composable
internal fun PlacementConfirmDialog(
    confirmation: PlacementConfirmation,
    thread: RiverPilotThread = confirmation.thread,
    onDismiss: () -> Unit,
    onConfirm: suspend () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var moving by remember(confirmation) { mutableStateOf(false) }
    var refusal by remember(confirmation) { mutableStateOf<String?>(null) }
    val verb = placementLabel(confirmation.target)
    val busyVerb = if (confirmation.target == Placement.Retired) "Retiring…" else "Moving…"
    val title = thread.title.ifEmpty { "Untitled" }
    val blocked = confirmation.target == Placement.Retired && thread.isRunning
    val effect =
        if (confirmation.target == Placement.Retired) {
            "Persistence turns off, so it stops waking itself."
        } else {
            "It keeps waking itself. To stop that, use Stop persisting."
        }
    val subthreads = confirmation.subthreads
    val subthreadNote =
        if (subthreads.isEmpty()) {
            null
        } else {
            val one = subthreads.size == 1
            val prefix =
                if (confirmation.target == Placement.Backlog) {
                    if (one) "Its persistent subthread moves with it and keeps waking itself"
                    else "${subthreads.size} persistent subthreads move with it and keep waking themselves"
                } else {
                    if (one) "Its persistent subthread retires with it"
                    else "${subthreads.size} persistent subthreads retire with it"
                }
            "$prefix: ${subthreads.joinToString(", ")}"
        }
    val unknownSubthreads = confirmation.unknownSubthreads
    val unknownNote =
        if (unknownSubthreads.isEmpty()) {
            null
        } else {
            val one = unknownSubthreads.size == 1
            val prefix =
                if (confirmation.target == Placement.Backlog) {
                    if (one) "Subthread persistence on another computer couldn’t be checked; if persistent it keeps waking itself"
                    else "Persistence for ${unknownSubthreads.size} subthreads on another computer couldn’t be checked; persistent ones keep waking themselves"
                } else {
                    if (one) "Subthread persistence on another computer couldn’t be checked; retiring turns persistence off"
                    else "Persistence for ${unknownSubthreads.size} subthreads on another computer couldn’t be checked; retiring turns persistence off"
                }
            "$prefix: ${unknownSubthreads.joinToString(", ")}"
        }
    CompactDialog(
        onDismissRequest = { if (!moving) onDismiss() },
        title = if (confirmation.target == Placement.Retired) "Retire thread?" else "Move to Backlog?",
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (confirmation.target == Placement.Retired) {
                    // Phone snapshots omit `closable`, so explain both outcomes rather than guessing from local history.
                    Text("“$title” will leave this list. Threads without saved content are permanently deleted. You can restore saved threads on your computer.")
                    if (blocked) {
                        Text("Stop the active turn before retiring this thread.", color = RiverPilotPalette.error)
                    } else if (thread.status == ThreadStatus.Waiting) {
                        Text("Retiring ends the current turn and skips the open question.", color = RiverPilotPalette.error)
                    }
                } else {
                    Text("“$title” will leave Active. You can move it back anytime.")
                    if (thread.isRunning) Text("Work will continue in Backlog.")
                }
                val otherChildren = confirmation.familyKeys.size - 1 - subthreads.size - unknownSubthreads.size
                if (otherChildren > 0) {
                    val count = if (otherChildren == 1) "1 subthread" else "$otherChildren subthreads"
                    Text("This move also affects $count.")
                }
                if (thread.isPersistent) Text(effect)
                if (subthreadNote != null) Text(subthreadNote)
                if (unknownNote != null) Text(unknownNote)
                refusal?.let { message ->
                    Text(
                        message,
                        color = MaterialTheme.colorScheme.error,
                        modifier = Modifier.testTag("placement-confirm-error").semantics { liveRegion = LiveRegionMode.Polite },
                    )
                }
            }
        },
    ) {
        DialogAction(stringResource(R.string.common_cancel), onDismiss, Modifier.testTag("placement-confirm-cancel"), enabled = !moving)
        DialogAction(
            if (moving) busyVerb else verb,
            primary = true,
            destructive = confirmation.target == Placement.Retired,
            enabled = !moving && !blocked,
            onClick = {
                if (moving) return@DialogAction
                moving = true
                refusal = null
                scope.launch {
                    try {
                        onConfirm()
                        onDismiss()
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (failure: Exception) {
                        refusal = failure.message ?: "Could not update thread placement."
                        moving = false
                    }
                }
            },
            modifier = Modifier.testTag("placement-confirm-accept"),
        )
    }
}

private val basicMarks = setOf(
    ThreadMark.Running, ThreadMark.Waiting, ThreadMark.Unread, ThreadMark.Quiet,
    ThreadMark.Failed, ThreadMark.Disconnected, ThreadMark.Stopped,
)

@Composable
internal fun ThreadRowView(
    row: ThreadRow,
    depth: Int,
    showHost: Boolean,
    online: Boolean,
    onOpen: () -> Unit,
    onAction: (Action) -> Unit,
    canEditPlacement: Boolean = false,
    pendingApproval: Boolean = false,
    onSetPlacement: ((Placement) -> Unit)? = null,
    isSelected: Boolean = false,
    connectionLabel: String? = null,
    pullRequests: List<DashboardPR> = emptyList(),
    waiting: Int = 0,
    waitingOn: ThreadWait? = null,
    syncing: Boolean = false,
    onPeek: (() -> Unit)? = null,
    onRename: (() -> Unit)? = null,
    onNotifications: (() -> ThreadNotificationOptions?)? = null,
    compact: Boolean = false,
    initialMenu: Boolean = false,
    placement: Placement = row.thread.placement,
    silentSince: String? = null,
) {
    val thread = row.thread
    var menu by remember(row.key) { mutableStateOf(ThreadMenuPage.Actions.takeIf { initialMenu }) }
    var actionWidth by remember { mutableIntStateOf(0) }
    val swipe = remember(row.key, online, thread.unread, thread.isRunning) { AnchoredDraggableState(false) }
    val anchors = remember(actionWidth) { DraggableAnchors { false at 0f; if (actionWidth > 0) true at -actionWidth.toFloat() } }
    SideEffect { swipe.updateAnchors(anchors) }
    val scope = rememberCoroutineScope()
    fun closeActions() { scope.launch { swipe.animateTo(false) } }
    fun choose(action: () -> Unit) {
        menu = null
        closeActions()
        action()
    }
    val peekLabel = stringResource(R.string.thread_peek_latest)
    val renameLabel = stringResource(R.string.thread_rename)
    val notificationLabel = stringResource(R.string.thread_alerts)
    val readLabel = if (thread.unread) "Mark as read" else "Mark as unread"
    val changeRead = { choose { onAction(Action.SetUnread(thread.id, !thread.unread)) } }
    val stop = { choose { onAction(Action.Stop(thread.id)) } }
    fun choosePlacement(target: Placement) = choose { onSetPlacement?.invoke(target) }
    val moves = remember(thread, canEditPlacement, pendingApproval, onSetPlacement != null) {
        if (onSetPlacement == null) emptyList() else placementActions(thread, canEditPlacement, pendingApproval)
    }
    val indent = threadIndent(depth)
    val windowWidth = LocalWindowInfo.current.containerSize.width
    val live = online && connectionLabel == null
    val pullRequest = threadPRBadge(pullRequests, live)
    val mark = row.displayMark(silentSince, live)
    val label = thread.markLabel(mark, row.alerts, waitingOn, connectionLabel)
    val state = listOfNotNull(
        connectionLabel.takeUnless { mark == ThreadMark.Cached },
        label,
        thread.badgeLabels(),
        pullRequest?.description,
        if (waiting > 0) pluralStringResource(R.plurals.threads_waiting, waiting, waiting) else null,
    ).joinToString(", ")
    val inlineTime = with(LocalDensity.current) { windowWidth.toDp() - indent >= 300.dp && fontScale <= 1.3f }
    val dense = compact && inlineTime
    val verticalInset = if (dense) 5.dp else 12.dp
    val time = when {
        placement != Placement.Active -> null
        thread.status != ThreadStatus.Idle && !thread.status.isBusy -> null
        thread.delegation == "finished" -> stringResource(R.string.conversation_finished)
        thread.status == ThreadStatus.Idle && thread.indicator?.sleepUntil == null -> messageAge(thread.lastUsedAt, sidebar = true)
        else -> null
    }
    val activity = when {
        thread.indicator?.let { it.reminderAt != null || it.pending || it.hold != null || it.persistent } == true -> label
        thread.isPersistent || thread.waitingOnTools == true -> label
        mark == ThreadMark.Waiting && row.alerts > 0 -> label
        mark in basicMarks -> row.activity
        else -> label
    }
    val detail = listOfNotNull(
        connectionLabel ?: activity,
        if (thread.role?.kind == "reviewer") stringResource(R.string.thread_reviewer) else null,
        row.hostName.takeIf { showHost && it.isNotEmpty() },
        time.takeUnless { inlineTime },
    ).joinToString(" · ")
    Box(Modifier.fillMaxWidth().clipToBounds().anchoredDraggable(swipe, Orientation.Horizontal, enabled = online)) {
        if (online) {
            // Slide the actions in with the thread. Even a full swipe only reveals them.
            val revealed = swipe.settledValue
            Row(Modifier.align(Alignment.CenterEnd).offset {
                IntOffset(actionWidth + swipe.requireOffset().roundToInt(), 0)
            }.onSizeChanged { actionWidth = it.width }
                .then(if (revealed) Modifier else Modifier.clearAndSetSemantics {})) {
                TextButton(enabled = revealed, onClick = changeRead, modifier = Modifier.testTag("row-read")) {
                    Text(if (thread.unread) "Read" else "Unread")
                }
                if (thread.isRunning) TextButton(enabled = revealed, onClick = stop, modifier = Modifier.testTag("row-stop")) {
                    Text("Stop", color = MaterialTheme.colorScheme.error)
                }
            }
        }
        Box(
            Modifier.fillMaxWidth().offset { IntOffset(swipe.requireOffset().roundToInt(), 0) }
                .then(if (menu != null) Modifier.background(RiverPilotPalette.card, RoundedCornerShape(20.dp)) else Modifier)
                .then(if (isSelected) Modifier.background(RiverPilotPalette.ink.copy(alpha = 0.08f)).semantics { selected = true } else Modifier)
                .combinedClickable(role = Role.Button, onClick = { if (swipe.settledValue) closeActions() else onOpen() },
                    onLongClickLabel = "Thread actions",
                    onLongClick =
                        if (online || onPeek != null || onNotifications != null) ({ menu = ThreadMenuPage.Actions })
                        else null,
                )
                .testTag("thread-${thread.id}").semantics {
                    stateDescription = state
                    customActions = buildList {
                        if (onPeek != null) add(CustomAccessibilityAction(peekLabel) { choose(onPeek); true })
                        if (onNotifications != null)
                            add(
                                CustomAccessibilityAction(notificationLabel) {
                                    closeActions()
                                    menu = ThreadMenuPage.Notifications
                                    true
                                }
                            )
                        if (!online) return@buildList
                        if (onRename != null) add(CustomAccessibilityAction(renameLabel) { choose(onRename); true })
                        add(CustomAccessibilityAction(readLabel) { changeRead(); true })
                        if (thread.isRunning) add(CustomAccessibilityAction("Stop") { stop(); true })
                        for (move in moves) {
                            if (move.enabled) add(CustomAccessibilityAction(placementLabel(move.placement)) { choosePlacement(move.placement); true })
                        }
                    }
                }
                .heightIn(
                    min = if (dense || detail.isEmpty()) RiverPilotMetrics.touchTarget else 67.dp
                )
                .padding(
                    start = listInset + indent,
                    end = listInset,
                    top = verticalInset,
                    bottom = verticalInset,
                ),
            contentAlignment = Alignment.CenterStart,
        ) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(rowGap), verticalAlignment = Alignment.Top) {
                if (placement == Placement.Active) StateMark(mark, Modifier.padding(top = 2.dp), unread = thread.unread)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        ThreadFlags(thread)
                        Text(
                            thread.title.ifEmpty { "Untitled" },
                            style = MaterialTheme.typography.bodyLarge,
                            color = RiverPilotPalette.primaryText,
                            fontWeight =
                                if (thread.unread) FontWeight.SemiBold else FontWeight.Normal,
                            maxLines = if (dense) 1 else 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    if (detail.isNotEmpty()) Row(verticalAlignment = Alignment.CenterVertically) {
                        if (showHost || !live) ComputerMark(row.hostName, live, syncing)
                        Text(detail, style = MaterialTheme.typography.bodySmall, color = RiverPilotPalette.muted,
                            maxLines = if (inlineTime) 1 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
                    }
                    if (!inlineTime) ThreadBadges(pullRequest, waiting)
                }
                if (inlineTime) ThreadBadges(pullRequest, waiting, time)
            }
        }
        ThreadPopup(menu, onNotifications, { menu = it }) { choice ->
            if (onPeek != null) ThreadMenuItem(ThreadGlyph.Peek, peekLabel) { choose(onPeek) }
            if (online) {
                ThreadMenuItem(if (thread.unread) ThreadGlyph.Read else ThreadGlyph.Unread, readLabel, onClick = changeRead)
                if (thread.isRunning) ThreadMenuItem(ThreadGlyph.Stop, "Stop", onClick = stop)
            }
            if (choice != null || online && onRename != null) {
                if (online || onPeek != null) ThreadMenuDivider()
                if (choice != null) ThreadNotificationMenuItem(choice, "row-thread-alerts") {
                    closeActions()
                    menu = ThreadMenuPage.Notifications
                }
                if (online && onRename != null) RenameThreadMenuItem { choose(onRename) }
            }
            if (online && moves.isNotEmpty()) {
                ThreadMenuDivider()
                for (move in moves) {
                    val glyph = when (move.placement) {
                        Placement.Active -> ThreadGlyph.Active
                        Placement.Backlog -> ThreadGlyph.Backlog
                        Placement.Retired -> ThreadGlyph.Retire
                    }
                    ThreadMenuItem(glyph, placementLabel(move.placement), enabled = move.enabled,
                        destructive = move.placement == Placement.Retired) { choosePlacement(move.placement) }
                }
            }
        }
    }
}

@Composable
private fun markColor(mark: ThreadMark): Color = when (mark.tone) {
    MarkTone.Error -> RiverPilotPalette.error
    MarkTone.Warning -> RiverPilotPalette.needsYouMark
    MarkTone.Unread -> RiverPilotPalette.unread
    MarkTone.Text -> RiverPilotPalette.ink
    MarkTone.Muted -> RiverPilotPalette.muted
    MarkTone.Subtle -> RiverPilotPalette.subtle
}

@Composable
internal fun StateMark(
    mark: ThreadMark, modifier: Modifier = Modifier, dimension: TextUnit = 16.sp,
    color: Color = markColor(mark), unread: Boolean = false,
) {
    val unreadInk = RiverPilotPalette.unread
    val markSize = with(LocalDensity.current) { dimension.toDp() }
    val spin = if (mark == ThreadMark.Running) {
        val angle by rememberInfiniteTransition(label = "Running thread").animateFloat(
            initialValue = 0f,
            targetValue = 360f,
            animationSpec = infiniteRepeatable(tween(1150, easing = LinearEasing)),
            label = "Arc rotation",
        )
        Modifier.graphicsLayer { rotationZ = angle }
    } else Modifier
    Canvas(modifier.size(markSize).then(spin)) {
        val unit = size.minDimension / 16f
        val radius = 5f * unit
        val corner = Offset(center.x - radius, center.y - radius)
        val bounds = Size(radius * 2, radius * 2)
        val stroke = Stroke(width = 1.5f * unit)
        when (mark.shape) {
            MarkShape.Diamond -> drawPath(Path().apply {
                moveTo(center.x, center.y - radius)
                lineTo(center.x + radius, center.y)
                lineTo(center.x, center.y + radius)
                lineTo(center.x - radius, center.y)
                close()
            }, color)
            MarkShape.Square -> drawRoundRect(color, corner, bounds, CornerRadius(2f * unit))
            MarkShape.DashedRing -> drawCircle(color, radius = 4.25f * unit, style = Stroke(width = stroke.width,
                pathEffect = PathEffect.dashPathEffect(floatArrayOf(2.7f * unit, 1.8f * unit))))
            MarkShape.Arc -> drawArc(color, -45f, 270f, useCenter = false, topLeft = corner, size = bounds,
                style = Stroke(width = 2f * unit, cap = StrokeCap.Round))
            MarkShape.Dot -> drawCircle(color, radius = radius)
            MarkShape.Ring -> drawCircle(color, radius = 4.25f * unit, style = stroke)
        }
        if (unread && mark != ThreadMark.Unread) {
            if (mark == ThreadMark.Running) drawCircle(unreadInk, radius = 3f * unit)
            else drawCircle(unreadInk, radius = 2.5f * unit, center = Offset(13f * unit, 3f * unit))
        }
    }
}

