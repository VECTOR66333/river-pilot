package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.AppRoute
import ai.river.pilot.AppTab
import ai.river.pilot.R
import ai.river.pilot.kit.ConnectionNotice
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.DashboardSearch
import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.NeedsInbox
import ai.river.pilot.kit.PairingConnectionStatus
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.StopAllReport
import ai.river.pilot.kit.ThreadGrouping
import ai.river.pilot.kit.Attention
import ai.river.pilot.kit.ThreadTriage
import ai.river.pilot.kit.WarpSection
import ai.river.pilot.kit.cleanHostDisplayName
import ai.river.pilot.kit.isUnpairedHost
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.filterNotNull

private val rootControlSize = 34.dp
private val rootControlPadding = (RiverPilotMetrics.touchTarget - rootControlSize) / 2

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RootScreen(model: AppModel) {
    if (!model.connects) PairingScreen(model)
    else {
        val sheets = remember { mutableIntStateOf(0) }
        CompositionLocalProvider(LocalSheetCount provides sheets) {
            Column(Modifier.fillMaxSize()) {
                // The Add computer wizard has its own progress UI.
                val pairing = !model.showAddComputer && model.pairingState !is AppModel.PairingState.Idle
                val overSheet = pairing && sheets.intValue > 0
                if (pairing && !overSheet) PairingBanner(model)
                PairedShell(model)
                if (overSheet) PairingBanner(model, overSheet = true)
            }
        }
    }
    // A new link must be confirmed above the current destination, never behind it.
    model.offeredLink?.let { link -> OfferedLinkDialog(model, link) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ColumnScope.PairedShell(model: AppModel) {
    var placement by rememberSaveable { mutableStateOf(Placement.Active) }
    val screens = rememberSaveableStateHolder()
    val listWidth = rememberSaveable { mutableFloatStateOf(0f) }
    val currentRoute = model.currentRoute

    var composing by rememberSaveable { mutableStateOf(false) }
    var questions by rememberSaveable { mutableStateOf(false) }
    var selectedRequest by rememberSaveable { mutableStateOf<String?>(null) }
    // Keep search index warm across thread/settings pushes so Back has zero flash.
    var cachedSearchIndex by remember { mutableStateOf<DashboardSearch?>(null) }

    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(model, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { model.dashboard.follow(model.store) }
    }

    fun closeInbox() {
        selectedRequest = null
        questions = false
    }
    // Keep the tab composed, but release covered draft owners so edits flush to disk.
    val utility = model.showSettings || model.showAddComputer
    val visibleRoute = currentRoute.takeUnless { utility }
    val covered = utility || (questions && currentRoute == null) || model.selectedPR != null
    Box(Modifier.weight(1f).fillMaxWidth().then(if (covered) Modifier.clearAndSetSemantics {} else Modifier)) {
        ThreadPanes(
            allowSplit = model.selectedTab == AppTab.Threads && (!questions || visibleRoute == null),
            detailOpen = visibleRoute != null,
            preferredWidth = listWidth,
            list = {
                RootTabsShell(
                    model = model,
                    placement = placement,
                    onPlacement = { placement = it },
                    screens = screens,
                    composing = composing && !utility,
                    onComposing = { composing = it },
                    onQuestions = { model.select(model.selectedTab); questions = true },
                    cachedSearchIndex = cachedSearchIndex,
                    onCachedSearchIndex = { cachedSearchIndex = it },
                )
            },
            detail = {
                if (visibleRoute == null) Text(stringResource(R.string.wide_select_thread), color = RiverPilotPalette.muted)
                else RouteDetail(model, visibleRoute, screens) {
                    closeInbox()
                    model.showThreadListAfterMove()
                }
            },
        )
    }
    if (questions && currentRoute == null) {
        fun back() {
            if (selectedRequest != null) selectedRequest = null else closeInbox()
        }
        InboxScaffold(selectedRequest != null, ::back, ::closeInbox) {
            screens.SaveableStateProvider("questions") {
                QuestionsScreen(model, selectedRequest) { selectedRequest = it }
            }
        }
    }
    model.selectedPR?.let { PullRequestDetail(model, it) { model.selectedPR = null } }
    if (model.showSettings) {
        val done = {
            model.closeAddComputer()
            model.showSettings = false
        }
        PilotSheet(done, dismissOnBack = false) {
            BackHandler(onBack = done)
            SettingsScreen(model, onDone = done)
        }
    } else if (model.showAddComputer) {
        PilotSheet(model::closeAddComputer, dismissOnBack = false) {
            BackHandler(onBack = model::closeAddComputer)
            AddComputerScreen(model, onBack = model::closeAddComputer)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun InboxScaffold(
    selectedRequest: Boolean,
    onBack: () -> Unit,
    onClose: () -> Unit,
    content: @Composable () -> Unit,
) {
    PilotSheet(onClose, dismissOnBack = !selectedRequest) {
        BackHandler(enabled = selectedRequest, onBack = onBack)
        val back = stringResource(R.string.inbox_back)
        SheetHeader(
            stringResource(R.string.inbox_title), onBack, label = if (selectedRequest) back else "Close",
            navigationModifier = if (selectedRequest) Modifier.semantics { contentDescription = back } else Modifier,
            trailing = if (!selectedRequest) null else ({
                IconButton(onClick = onClose, modifier = Modifier.testTag("needs-close")) {
                    Icon(Icons.Filled.Close, stringResource(R.string.inbox_close))
                }
            }),
        )
        Box(Modifier.fillMaxSize().imePadding()) { content() }
    }
}

@Composable
private fun RouteDetail(
    model: AppModel,
    currentRoute: AppRoute,
    screens: androidx.compose.runtime.saveable.SaveableStateHolder,
    onPlacementMove: () -> Unit,
) {
    BackHandler(onBack = model::back)
    val page = when (currentRoute) {
        is AppRoute.Thread -> "thread/${currentRoute.key.host}/${currentRoute.key.thread}"
        is AppRoute.Plan -> "plan/${currentRoute.host}/${currentRoute.id}"
        is AppRoute.Brief -> "brief/${currentRoute.host}/${currentRoute.id}"
    }
    DisposableEffect(currentRoute) {
        onDispose { if (!model.retains(currentRoute)) screens.removeState(page) }
    }
    screens.SaveableStateProvider(page) {
        when (currentRoute) {
            is AppRoute.Thread -> ThreadScreen(
                model,
                currentRoute.key,
                onBack = model::back,
                onSettings = { model.showSettings = true },
                onPlacementMove = onPlacementMove,
            )
            is AppRoute.Plan -> PlanDetailScreen(model = model, hostId = currentRoute.host, planId = currentRoute.id, onBack = model::back)
            is AppRoute.Brief -> BriefDetailScreen(model = model, hostId = currentRoute.host, briefId = currentRoute.id, onBack = model::back)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RootTabsShell(
    model: AppModel,
    placement: Placement,
    onPlacement: (Placement) -> Unit,
    screens: androidx.compose.runtime.saveable.SaveableStateHolder,
    composing: Boolean,
    onComposing: (Boolean) -> Unit,
    onQuestions: () -> Unit,
    cachedSearchIndex: DashboardSearch?,
    onCachedSearchIndex: (DashboardSearch?) -> Unit,
) {
    val computers = rememberThreadComputers(model)
    val hosts = computers.hosts
    val tab = model.selectedTab
    val preferred = model.unifiedOrderingHost(hosts)
    val observer = LocalChatRecompositionObserver.current
    val fleet = remember(hosts, model.orderingHost, preferred, computers.liveHosts) {
        observer?.onRootFleetComputed()
        ThreadTriage.fleet(hosts, includeBacklog = true, orderingHost = model.orderingHost, preferredOrderingHost = preferred, liveHosts = computers.liveHosts)
    }
    val waitingCount = remember(fleet) { fleet.count { it.attention == Attention.Waiting } }
    val needs = model.store.needs.collectAsStateWithLifecycle()
    // A refresh that only changes request details need not invalidate the shell.
    val requests by remember(hosts, needs) { derivedStateOf { NeedsInbox.openCount(hosts, needs.value) } }
    val chiefHost = if (ThreadGrouping.isAllHosts(model.orderingHost)) model.preferredComputer(hosts) else model.orderingHost
    val chief = remember(fleet, chiefHost) {
        ThreadTriage.chief(fleet, chiefHost)
    }
    observer?.let { SideEffect { it.onRootTabsShellComposed() } }
    val threads = tab == AppTab.Threads
    val page = if (tab == AppTab.Threads) "tab/Threads/$placement/${model.orderingHost}" else "tab/${tab.name}"
    var headerScrolled by remember(page) { mutableStateOf(false) }
    val history = model.store.placementUndo
    val moves by history.moves.collectAsStateWithLifecycle()
    val batch = remember(moves) { moves.filter { it.visible } }
    val showBar = threads && batch.isNotEmpty()
    val showPill = threads && !showBar && model.showRequestPill && requests > 0
    if (threads) PlacementErrors(history)
    var expanded by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(showBar) { if (!showBar) expanded = false }
    val notices = remember { SnackbarHostState() }
    LaunchedEffect(model) {
        model.stopAllNotice.filterNotNull().collectLatest { message ->
            notices.currentSnackbarData?.dismiss()
            notices.showSnackbar(message)
            model.clearStopAllNotice(message)
        }
    }
    RootTabsFrame(
        tab = tab,
        headerScrolled = headerScrolled,
        notices = notices,
        pillCount = if (showPill) requests else 0,
        onQuestions = onQuestions,
        controls = {
            val rootHostId = resolveRootHostId(model.orderingHost, hosts, model.pairings)
            if (threads) {
                ConnectionStatus(model, rootHostId, onSettings = { model.showSettings = true }, showHost = true, compact = true)
                Box(Modifier.weight(1f)) { ComputerPicker(model, hosts, rootHostId) }
                if (placement == Placement.Active && chief != null) {
                    ChiefButton(chief.thread.unread) { model.selectThread(chief.key) }
                }
                Box {
                    SidebarOptions(model, placement, onPlacement, onQuestions) {
                        history.review()
                        expanded = true
                    }
                }
            } else Box(Modifier.weight(1f)) {
                ConnectionStatus(model, rootHostId, onSettings = { model.showSettings = true }, showHost = true, compact = headerScrolled)
            }
        },
        banner = { UpdateBanner(model.updates) },
        bar = if (!showBar) null else { clearance ->
            PlacementUndoBar(history, batch, expanded, { expanded = !expanded }, Modifier.padding(bottom = clearance))
        },
        dock = {
            // A host can signal waiting threads without exposing their individual requests.
            FloatingDock(tab, maxOf(waitingCount, requests), model::select, { onComposing(true) }, unreadBriefs = unreadBriefCount(model, hosts))
        },
    ) { bottomClearance ->
        screens.SaveableStateProvider(page) {
            when (tab) {
                AppTab.Threads -> ThreadListScreen(model, placement, bottomClearance, notices) { onPlacement(Placement.Active) }
                AppTab.Docs -> DocsScreen(model, bottomClearance) { headerScrolled = it }
                AppTab.PullRequests -> PullRequestsScreen(model, bottomClearance) { headerScrolled = it }
                AppTab.Search -> SearchScreen(model, fleet, bottomClearance, cachedSearchIndex, onCachedSearchIndex) { headerScrolled = it }
            }
        }
    }
    if (composing) NewMessageSheet(model) { onComposing(false) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RootTabsFrame(
    tab: AppTab,
    headerScrolled: Boolean,
    notices: SnackbarHostState,
    pillCount: Int,
    onQuestions: () -> Unit,
    controls: @Composable RowScope.() -> Unit,
    banner: @Composable () -> Unit = {},
    bar: (@Composable (Dp) -> Unit)? = null,
    dock: @Composable () -> Unit,
    content: @Composable (Dp) -> Unit,
) {
    val observer = LocalChatRecompositionObserver.current
    val density = LocalDensity.current
    val ime = WindowInsets.ime
    val keyboard by remember(ime, density) { derivedStateOf { ime.getBottom(density) > 0 } }
    val pageColor = RiverPilotPalette.page
    val showBar = bar != null
    val dockClearance = if (pillCount > 0) floatingDockClearance + RiverPilotMetrics.touchTarget else floatingDockClearance
    Scaffold(containerColor = pageColor, contentColor = MaterialTheme.colorScheme.onSurface,
        // Above the floating dock, which the page draws over its own content.
        snackbarHost = { if (!showBar) SnackbarHost(notices, Modifier.padding(bottom = if (keyboard) 0.dp else dockClearance)) },
        topBar = {
            Box(
                Modifier.fillMaxWidth().background(pageColor).windowInsetsPadding(TopAppBarDefaults.windowInsets)
                    .heightIn(min = RiverPilotMetrics.topBarHeight)
                    .padding(horizontal = RiverPilotMetrics.pageMargin - rootControlPadding),
                contentAlignment = Alignment.Center,
            ) {
                if (tab != AppTab.Threads && headerScrolled) {
                    Text(
                        when (tab) {
                            AppTab.Threads -> stringResource(R.string.tab_threads)
                            AppTab.Docs -> stringResource(R.string.tab_docs)
                            AppTab.PullRequests -> stringResource(R.string.tab_pull_requests)
                            AppTab.Search -> stringResource(R.string.tab_search)
                        },
                        modifier = Modifier.padding(horizontal = RiverPilotMetrics.touchTarget).semantics { heading() },
                        style = MaterialTheme.typography.titleMedium, color = RiverPilotPalette.ink,
                        maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, content = controls)
            }
        },
    ) { padding ->
        Box(Modifier.fillMaxSize().padding(padding).consumeWindowInsets(padding).imePadding()) {
            val bottomClearance = if (keyboard) 8.dp else dockClearance
            observer?.let { SideEffect { it.onRootTabsContentComposed() } }
            Column(Modifier.fillMaxSize()) {
                banner()
                Box(Modifier.weight(1f).fillMaxWidth()) { content(if (showBar) 8.dp else bottomClearance) }
                if (bar != null) {
                    SnackbarHost(notices)
                    bar(bottomClearance)
                }
            }
            if (!keyboard) Column(Modifier.align(Alignment.BottomCenter), horizontalAlignment = Alignment.CenterHorizontally) {
                if (pillCount > 0) RequestPill(pillCount, onQuestions)
                dock()
            }
        }
    }
}

@Composable
private fun ComputerPicker(model: AppModel, hosts: List<HostState>, connectedHost: String?) {
    val entries = remember(hosts, model.pairings) { model.knownComputerEntries(hosts) }
    ComputerPickerContent(
        entries, model.orderingHost, connectedHost,
        pairedName = { model.pairingFor(it)?.hostName },
        onSelect = model::chooseOrderingHost,
    ) {
        val connection by model.store.connection.collectAsStateWithLifecycle()
        val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
        val statuses by model.pairingStatuses.collectAsStateWithLifecycle()
        return@ComputerPickerContent { id -> effectiveHostConnection(id, connection, hostConnections, statuses) }
    }
}

@Composable
internal fun ComputerPickerContent(
    entries: List<HostState>,
    saved: String,
    connectedHost: String?,
    pairedName: (String) -> String?,
    onSelect: (String) -> Unit,
    initiallyOpen: Boolean = false,
    connections: @Composable () -> (String) -> ConnectionState,
) {
    val unified = ThreadGrouping.isAllHosts(saved)
    // Keep the name beside the connection dot in sync with it. An unavailable sidebar stays
    // selected in the menu; never silently retarget its list or actions to the connected computer.
    val current = entries.firstOrNull { it.id == connectedHost }
    val missing = !unified && saved != connectedHost
    val all = stringResource(R.string.sidebar_all_computers)
    val fallback = stringResource(R.string.sidebar_mac)
    val label = when {
        current != null -> cleanHostDisplayName(current.name) ?: cleanHostDisplayName(pairedName(current.id)) ?: fallback
        missing -> stringResource(R.string.sidebar_saved)
        else -> all
    }
    if (entries.size <= 1 && !missing) {
        Text(label, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
        return
    }
    var open by remember { mutableStateOf(initiallyOpen) }
    TextButton(onClick = { open = true }, modifier = Modifier.testTag("sidebar-host"), contentPadding = PaddingValues(horizontal = 4.dp)) {
        Text(label, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleSmall, color = RiverPilotPalette.ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(18.dp), tint = RiverPilotPalette.muted)
    }
    DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
        val connectionFor = connections()
        Choice(all, selected = unified, modifier = Modifier.testTag("sidebar-host-all")) {
            onSelect(ThreadGrouping.ALL_HOSTS)
            open = false
        }
        if (missing) Choice(stringResource(R.string.sidebar_saved), selected = true) { open = false }
        for (host in entries) {
            val conn = connectionFor(host.id)
            val dot = when {
                host.online && conn == ConnectionState.Open -> StatusColors.online
                conn == ConnectionState.Connecting -> RiverPilotPalette.subtle
                else -> MaterialTheme.colorScheme.outline
            }
            Choice(cleanHostDisplayName(host.name) ?: fallback, selected = host.id == saved, modifier = Modifier.testTag("sidebar-host-${host.id}"), statusColor = dot) {
                onSelect(host.id)
                open = false
            }
        }
    }
}

/** Placement, cross-computer inbox and controls for running threads. */
@Composable
private fun SidebarOptions(
    model: AppModel,
    placement: Placement,
    onPlacement: (Placement) -> Unit,
    onQuestions: () -> Unit,
    onReviewMoves: () -> Unit,
) {
    val computers = rememberThreadComputers(model)
    val pairedStatuses = computers.pairingStatuses
    val stopAllBusy by model.stopAllBusy.collectAsStateWithLifecycle()
    val directHostIds: Set<String>? =
        remember(model.pairings, pairedStatuses) {
            when {
                pairedStatuses.isNotEmpty() -> pairedStatuses.filterValues { it.state == ConnectionState.Open }.keys
                model.pairings.isNotEmpty() -> model.pairings.mapTo(HashSet()) { it.hostId }
                else -> null
            }
        }
    SidebarOptionsContent(
        computers, directHostIds, stopAllBusy, placement, onPlacement, onQuestions,
        model.showRequestPill, model::chooseRequestPill,
        preferredHost = { model.unifiedOrderingHost(computers.hosts) },
        runScope = { stop, targets -> model.runStopOrResumeAll(stop, targets) },
        moveOptions = { close ->
            val history = model.store.placementUndo
            val moves by history.moves.collectAsStateWithLifecycle()
            MoveOptions(moves.map(::MoveSummary), { history.undo(it) }, onReviewMoves, close)
        },
        arrange = { id, sections, close -> ArrangeWarpsSheet(model, id, placement, sections, onClose = close) },
    )
}

@Composable
internal fun SidebarOptionsContent(
    computers: ThreadComputers,
    directHostIds: Set<String>?,
    stopAllBusy: Boolean,
    placement: Placement,
    onPlacement: (Placement) -> Unit,
    onQuestions: () -> Unit,
    showRequestPill: Boolean,
    onRequestPill: (Boolean) -> Unit,
    preferredHost: () -> String?,
    runScope: (Boolean, List<HostState>) -> Unit,
    moveOptions: @Composable (close: () -> Unit) -> Unit,
    arrange: @Composable (String, List<WarpSection>, () -> Unit) -> Unit,
    initiallyOpen: Boolean = false,
    initialStopHost: String? = null,
    initialScopeStop: Boolean? = null,
) {
    var open by remember { mutableStateOf(initiallyOpen) }
    var stopHost by rememberSaveable { mutableStateOf(initialStopHost) }
    var scopeDialogStop by rememberSaveable { mutableStateOf(initialScopeStop) }
    val (hosts, computerEntries, saved, pairedNames, connection, hostConnections, pairedStatuses) = computers
    val unified = computers.unified
    var arranging by rememberSaveable(saved, placement) { mutableStateOf<String?>(null) }
    val multiComputer = computerEntries.size > 1
    val onlineHosts = remember(hosts, connection, hostConnections, pairedStatuses) {
        hosts.filter { it.online && effectiveHostConnection(it.id, connection, hostConnections, pairedStatuses) == ConnectionState.Open }.sortedBy { it.id }
    }
    val explicitTarget = when { !unified -> hosts.firstOrNull { it.id == saved }; !multiComputer -> hosts.singleOrNull(); else -> null }
    val reachable = (if (unified && multiComputer) onlineHosts.isNotEmpty() else explicitTarget != null && onlineHosts.any { it.id == explicitTarget.id }) && !stopAllBusy
    IconButton(onClick = { open = true }, modifier = Modifier.testTag("sidebar-options")) {
        Icon(
            Icons.Filled.MoreVert, contentDescription = stringResource(R.string.sidebar_options),
            modifier = Modifier.size(rootControlSize).background(RiverPilotPalette.card, CircleShape)
                .border(0.5.dp, RiverPilotPalette.border, CircleShape).padding(9.dp),
            tint = RiverPilotPalette.ink,
        )
    }
    DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
        if (placement != Placement.Retired) {
            // The unified list can contain warps ordered by different computers. Name the
            // target before opening the editor and never redirect an edit to another host.
            val editors = remember(hosts, saved, placement, pairedNames) {
                ThreadGrouping.byWarp(hosts, saved, placement, preferredHost())
                    .filter { it.warpId != null }.mapTo(mutableSetOf()) { it.hostId }
            }
            for (host in computerEntries) {
                if (host.id !in editors || host.snapshot?.capabilities?.warpEdits != true ||
                    !host.hasCurrentSnapshot || !isHostConnected(host, connection, hostConnections, pairedStatuses)) continue
                val label = if (multiComputer && unified) {
                    val name = cleanHostDisplayName(host.name) ?: cleanHostDisplayName(pairedNames[host.id]) ?: stringResource(R.string.sidebar_mac)
                    stringResource(R.string.sidebar_arrange_on, name)
                } else stringResource(R.string.sidebar_arrange)
                DropdownMenuItem(
                    text = { Text(label) },
                    onClick = { open = false; arranging = host.id },
                    modifier = Modifier.testTag("sidebar-arrange-${host.id}"),
                )
            }
        }
        DropdownMenuItem(text = { Text(stringResource(R.string.inbox_title), style = MaterialTheme.typography.titleMedium) }, onClick = { open = false; onQuestions() }, modifier = Modifier.testTag("needs-inbox"))
        DropdownMenuItem(text = { Text(stringResource(R.string.sidebar_show_requests)) },
            leadingIcon = { Checkbox(checked = showRequestPill, onCheckedChange = null) },
            modifier = Modifier.testTag("show-request-pill").semantics { toggleableState = androidx.compose.ui.state.ToggleableState(showRequestPill) },
            onClick = { onRequestPill(!showRequestPill); open = false },
        )
        moveOptions { open = false }
        HorizontalDivider()
        DropdownMenuItem(text = { Text(stringResource(R.string.sidebar_stop_threads)) }, enabled = reachable, onClick = {
            open = false
            when { explicitTarget != null -> stopHost = explicitTarget.id; onlineHosts.size == 1 -> stopHost = onlineHosts[0].id; onlineHosts.size > 1 -> scopeDialogStop = true }
        }, modifier = Modifier.testTag("stop-all"))
        DropdownMenuItem(
            text = { Text(stringResource(R.string.sidebar_resume_threads)) },
            enabled = reachable,
            modifier = Modifier.testTag("resume-all"),
            onClick = {
                open = false
                when { explicitTarget != null -> runScope(false, listOf(explicitTarget)); onlineHosts.size == 1 -> runScope(false, onlineHosts); onlineHosts.size > 1 -> scopeDialogStop = false }
            },
        )
        HorizontalDivider()
        for ((option, label) in listOf(Placement.Active to R.string.sidebar_active, Placement.Backlog to R.string.sidebar_backlog, Placement.Retired to R.string.sidebar_retired)) {
            Choice(stringResource(label), selected = placement == option) {
                onPlacement(option)
                open = false
            }
        }
    }
    arranging?.let { id ->
        val sections = remember(hosts, id, placement) {
            ThreadTriage.arrangeSections(ThreadGrouping.byWarp(hosts, id, placement))
        }
        if (hosts.firstOrNull { it.id == id }?.snapshot?.capabilities?.warpEdits == true && sections.any { it.warpId != null }) {
            arrange(id, sections) { arranging = null }
        } else LaunchedEffect(id) { arranging = null }
    }
    scopeDialogStop?.let { isStop ->
        if (onlineHosts.isEmpty()) LaunchedEffect(isStop) { scopeDialogStop = null }
        else HostScopeDialog(onlineHosts, hosts, pairedNames, directHostIds, isStop, onDismiss = { scopeDialogStop = null }) { scopeDialogStop = null; runScope(isStop, it) }
    }
    if (stopHost != null) {
        val target = onlineHosts.firstOrNull { it.id == stopHost }
        if (target == null) {
            LaunchedEffect(stopHost) { stopHost = null }
        } else {
            StopAllDialog(target, hosts, pairedNames, directHostIds, onDismiss = { stopHost = null }) {
                stopHost = null
                runScope(true, listOf(target))
            }
        }
    }
}

@Composable
internal fun MoveOptions(moves: List<MoveSummary>, undo: (String) -> Unit, onReviewMoves: () -> Unit, close: () -> Unit) {
    moves.firstOrNull { !it.undoing }?.let { latest ->
        DropdownMenuItem(
            text = { Text("Undo move of “${latest.title}”", maxLines = 2, overflow = TextOverflow.Ellipsis) },
            onClick = { close(); undo(latest.token) },
        )
    }
    if (moves.isNotEmpty()) {
        DropdownMenuItem(text = { Text("Review thread moves") }, onClick = { close(); onReviewMoves() })
    }
}

@Composable
private fun HostScopeDialog(
    hosts: List<HostState>,
    allHosts: List<HostState>,
    pairedNames: Map<String, String>,
    directHostIds: Set<String>?,
    isStop: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (List<HostState>) -> Unit,
) {
    var picked by rememberSaveable(isStop) { mutableStateOf<String?>(null) }
    val targets = when (picked) { null -> emptyList(); ThreadGrouping.ALL_HOSTS -> hosts; else -> hosts.filter { it.id == picked } }
    val prefix = if (isStop) "stop-all" else "resume-all"
    @Composable fun Option(label: String, detail: String?, selected: Boolean, tag: String, onSelect: () -> Unit) {
        Row(Modifier.fillMaxWidth().clickable(onClick = onSelect).padding(vertical = 4.dp).testTag(tag), verticalAlignment = Alignment.CenterVertically) {
            RadioButton(selected = selected, onClick = onSelect); Spacer(Modifier.width(8.dp))
            Column { Text(label, style = MaterialTheme.typography.bodyMedium); if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall, color = RiverPilotPalette.muted) }
        }
    }
    CompactDialog(
        onDismissRequest = onDismiss,
        title = stringResource(if (isStop) R.string.sidebar_stop_confirm else R.string.sidebar_resume_threads),
        text = {
            Column {
                Text(stringResource(if (isStop) R.string.sidebar_stop_choose_computer else R.string.sidebar_resume_choose_computer))
                Spacer(Modifier.size(8.dp))
                for (host in hosts) {
                    val (running, queued) = StopAllReport.counts(listOf(host), allHosts, directHostIds)
                    val detail = if (isStop) {
                        pluralStringResource(R.plurals.sidebar_stop_running, running, running) +
                            if (queued > 0) " · ${pluralStringResource(R.plurals.sidebar_stop_queued, queued, queued)}" else ""
                    } else null
                    Option(StopAllReport.pickerLabel(host, allHosts, pairedNames, directHostIds), detail, picked == host.id, "$prefix-host-${host.id}") { picked = host.id }
                }
                Option(stringResource(R.string.sidebar_all_computers), pluralStringResource(R.plurals.sidebar_online_computers, hosts.size, hosts.size), picked == ThreadGrouping.ALL_HOSTS, "$prefix-host-all") { picked = ThreadGrouping.ALL_HOSTS }
                if (isStop && targets.isNotEmpty()) {
                    Spacer(Modifier.size(8.dp))
                    Text(StopAllReport.confirmation(targets, allHosts, pairedNames, directHostIds), style = MaterialTheme.typography.bodySmall, color = RiverPilotPalette.muted)
                }
            }
        },
    ) {
        DialogAction(stringResource(R.string.common_cancel), onDismiss)
        DialogAction(
            stringResource(if (isStop) R.string.sidebar_stop else R.string.sidebar_resume),
            onClick = { if (targets.isNotEmpty()) onConfirm(targets) },
            enabled = targets.isNotEmpty(),
            modifier = Modifier.testTag("$prefix-confirm"),
            primary = true,
            destructive = isStop,
        )
    }
}

/** Says what Stop All will do on `host` before it does it, as the desktop's confirmation does. */
@Composable
private fun StopAllDialog(
    host: HostState,
    allHosts: List<HostState>,
    pairedNames: Map<String, String>,
    directHostIds: Set<String>?,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    CompactDialog(
        onDismissRequest = onDismiss,
        title = stringResource(R.string.sidebar_stop_confirm),
        text = { Text(StopAllReport.confirmation(listOf(host), allHosts, pairedNames, directHostIds)) },
    ) {
        DialogAction(stringResource(R.string.common_cancel), onDismiss)
        DialogAction(stringResource(R.string.sidebar_stop), onConfirm, Modifier.testTag("stop-all-confirm"), primary = true, destructive = true)
    }
}

@Composable
private fun Choice(
    label: String,
    selected: Boolean,
    modifier: Modifier = Modifier,
    statusColor: androidx.compose.ui.graphics.Color? = null,
    onClick: () -> Unit,
) {
    DropdownMenuItem(
        text = { Text(label) },
        leadingIcon = { RadioButton(selected = selected, onClick = null) },
        trailingIcon =
            statusColor?.let { color ->
                { Spacer(Modifier.size(8.dp).background(color, CircleShape)) }
            },
        modifier = modifier.semantics { this.selected = selected },
        onClick = onClick,
    )
}

/**
 * Resolves which computer the home-screen header's ConnectionStatus tracks, ignoring a stale or
 * unpaired `orderingHost` so the header never falls back to "River Pilot · Offline" while a
 * paired computer is online or saved.
 */
internal fun resolveRootHostId(
    orderingHost: String,
    hosts: List<HostState>,
    pairings: List<DirectPairing>,
): String? {
    if (ThreadGrouping.isAllHosts(orderingHost)) {
        val known = (hosts.map { it.id } + pairings.map { it.hostId }).toSet()
        return if (known.size > 1) null else known.firstOrNull()
    }
    return orderingHost.takeIf { id ->
        hosts.any { it.id == id } || pairings.any { it.hostId == id }
    } ?: hosts.firstOrNull { it.online }?.id
        ?: hosts.firstOrNull()?.id
        ?: pairings.firstOrNull()?.hostId
}

/**
 * Resolves `hostId`'s active-route connection state: `MultiRelay`'s per-host
 * route (`hostConnections[hostId]`, which stays open when reachable via a hub
 * proxy even if its direct pairing is offline) takes precedence over the direct
 * pairing slot status, falling back to aggregate `connection` for single-relay
 * transports.
 */
internal fun effectiveHostConnection(
    hostId: String,
    connection: ConnectionState,
    hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(),
): ConnectionState = hostConnections[hostId] ?: pairingStatuses[hostId]?.state ?: connection

/** Whether `host` has an open connection and is either synced or actively syncing its snapshot. */
internal fun isHostReachable(
    host: HostState,
    connection: ConnectionState,
    hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(),
): Boolean =
    effectiveHostConnection(host.id, connection, hostConnections, pairingStatuses) == ConnectionState.Open &&
        host.online && host.error == null && (host.snapshot != null || host.syncing)

/** Whether `host` is open, online, error-free, and has finished syncing its snapshot. */
internal fun isHostConnected(
    host: HostState,
    connection: ConnectionState,
    hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(),
): Boolean =
    effectiveHostConnection(host.id, connection, hostConnections, pairingStatuses) == ConnectionState.Open &&
        host.online && host.error == null && host.snapshot != null && !host.syncing

internal fun isHostSyncing(
    host: HostState,
    connection: ConnectionState,
    hostConnections: Map<String, ConnectionState> = emptyMap(),
    pairingStatuses: Map<String, PairingConnectionStatus> = emptyMap(),
): Boolean =
    effectiveHostConnection(host.id, connection, hostConnections, pairingStatuses) == ConnectionState.Open &&
        host.online && host.error == null && (host.syncing || host.snapshot == null)

/** The settings button; after a sustained outage it says so instead. */
@Composable
fun ConnectionStatus(
    model: AppModel,
    hostId: String?,
    onSettings: () -> Unit,
    showHost: Boolean = false,
    compact: Boolean = false,
    nowMillis: () -> Long = System::currentTimeMillis,
) {
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val pairingStatuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val pairedHostIds = remember(model.pairings) { model.pairings.mapTo(HashSet()) { it.hostId } }
    val unpaired = hostId != null && isUnpairedHost(hostId, hosts, pairedHostIds, connection)
    val reachable =
        !unpaired &&
            hosts.any {
                (hostId == null || it.id == hostId) &&
                    isHostReachable(it, connection, hostConnections, pairingStatuses)
            }
    val connected =
        !unpaired &&
            hosts.any {
                (hostId == null || it.id == hostId) &&
                    isHostConnected(it, connection, hostConnections, pairingStatuses)
            }
    val syncing = !unpaired && !connected && reachable
    var notice by remember(hostId) { mutableStateOf(ConnectionNotice()) }
    var now by remember(hostId) { mutableLongStateOf(nowMillis()) }
    LaunchedEffect(hostId, reachable, unpaired) {
        now = nowMillis()
        notice = notice.update(reachable || unpaired, now)
        while (!reachable && !unpaired) {
            now = nowMillis()
            delay(1_000)
        }
    }
    val offline = !unpaired && !reachable && notice.isVisible(now)
    val host = hosts.firstOrNull { it.id == hostId } ?: hosts.firstOrNull().takeIf { hostId == null }
    val pairedName = hostId?.let { model.pairingFor(it)?.hostName }
    var showingOffline by rememberSaveable(hostId) { mutableStateOf(false) }
    LaunchedEffect(unpaired) {
        if (unpaired) showingOffline = false
    }
    val knownCount = remember(hosts, model.pairings) { (hosts.map { it.id } + model.pairings.map { it.hostId }).toSet().size }
    val hostName = if (hostId == null && knownCount > 1) stringResource(R.string.sidebar_all_computers) else cleanHostDisplayName(host?.name) ?: cleanHostDisplayName(pairedName) ?: stringResource(R.string.app_name)
    ConnectionStatusButton(hostName, connected, offline, syncing, showHost, compact, onSettings) { showingOffline = true }
    if (showingOffline) OfflineSheet(model, hostId, onDismiss = { showingOffline = false }, onSettings = {
        showingOffline = false
        onSettings()
    })
}

@Composable
internal fun ConnectionStatusButton(
    hostName: String,
    connected: Boolean,
    offline: Boolean,
    syncing: Boolean,
    showHost: Boolean,
    compact: Boolean,
    onSettings: () -> Unit,
    onOffline: () -> Unit,
) {
    if (showHost) {
        val state = stringResource(when {
            offline -> R.string.connection_offline
            connected -> R.string.connection_connected
            syncing -> R.string.connection_syncing
            else -> R.string.connection_connecting
        })
        val settingsLabel = stringResource(if (offline) R.string.connection_settings else R.string.nav_settings)
        val dot = when {
            offline -> RiverPilotPalette.error
            connected -> RiverPilotPalette.success
            else -> RiverPilotPalette.subtle
        }
        val touchTarget = if (compact) Modifier.size(RiverPilotMetrics.touchTarget) else Modifier.heightIn(min = RiverPilotMetrics.touchTarget)
        TextButton(
            onClick = if (offline) onOffline else onSettings,
            contentPadding = PaddingValues(horizontal = rootControlPadding),
            modifier = touchTarget.testTag("settings").semantics {
                contentDescription = hostName
                stateDescription = state
                onClick(label = settingsLabel, action = null)
            },
        ) {
            Box(Modifier.size(rootControlSize).background(RiverPilotPalette.ink, CircleShape), contentAlignment = Alignment.Center) {
                Icon(painterResource(R.drawable.ic_river_pilot_mark), null, Modifier.size(18.dp), tint = RiverPilotPalette.page)
                Spacer(Modifier.align(Alignment.BottomEnd).offset(x = 1.dp, y = 1.dp)
                    .size(13.dp).background(RiverPilotPalette.page, CircleShape).padding(2.dp).background(dot, CircleShape))
            }
            if (!compact) {
                Spacer(Modifier.width(8.dp))
                Text(hostName, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleSmall,
                    color = RiverPilotPalette.ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Spacer(Modifier.width(6.dp))
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(16.dp), tint = RiverPilotPalette.muted)
            }
        }
    } else if (offline) {
        TextButton(onClick = onOffline, modifier = Modifier.testTag("settings")) {
            Text(stringResource(R.string.connection_host_offline, hostName), maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    } else {
        IconButton(onClick = onSettings, modifier = Modifier.testTag("settings")) {
            Icon(Icons.Filled.Settings, contentDescription = stringResource(R.string.nav_settings))
        }
    }
}

@Composable
internal fun rememberRootListState(onHeaderScrolled: (Boolean) -> Unit): LazyListState {
    val state = rememberLazyListState()
    val threshold = with(LocalDensity.current) { 96.dp.roundToPx() }
    val scrolled by remember(state, threshold) {
        derivedStateOf { state.firstVisibleItemIndex > 0 || state.firstVisibleItemScrollOffset > threshold }
    }
    LaunchedEffect(scrolled) { onHeaderScrolled(scrolled) }
    return state
}
