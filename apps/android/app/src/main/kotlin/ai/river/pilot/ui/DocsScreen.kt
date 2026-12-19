package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.AppRoute
import ai.river.pilot.AppTab
import ai.river.pilot.R
import ai.river.pilot.kit.BriefDetail
import ai.river.pilot.kit.BriefFilter
import ai.river.pilot.kit.BriefSummary
import ai.river.pilot.kit.BuildAttempt
import ai.river.pilot.kit.BuildBlock
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.DocCard
import ai.river.pilot.kit.DocPreview
import ai.river.pilot.kit.DocSegment
import ai.river.pilot.kit.HostDocsState
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ListedDoc
import ai.river.pilot.kit.PlanBuild
import ai.river.pilot.kit.PlanDetail
import ai.river.pilot.kit.PlanSummary
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.listedDocs
import ai.river.pilot.kit.ownerHostName
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * Plans & Briefs: a root page that lists each document as a page card, lazily reading its preview
 * as the card enters view and showing an illustrated empty state only once the computer has
 * answered.
 */
@Composable
fun DocsScreen(
    model: AppModel,
    bottomClearance: Dp,
    hostId: String? = null,
    preloadedPlans: List<PlanSummary>? = null,
    preloadedBriefs: List<BriefSummary>? = null,
    preloadedPreviews: Map<String, DocPreview> = emptyMap(),
    segmentState: MutableState<DocSegment> = rememberSaveable { mutableStateOf(DocSegment.Plans) },
    onHeaderScrolled: (Boolean) -> Unit = {},
) {
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
    val pairingStatuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val docsByHost by model.docs.hosts.collectAsStateWithLifecycle()
    var segment by segmentState
    val scope = rememberCoroutineScope()

    val marks by model.docs.marks.collectAsStateWithLifecycle()
    var filter by rememberSaveable { mutableStateOf(BriefFilter.All) }
    var selection by rememberSaveable { mutableStateOf<String?>(null) }
    val known = remember(hosts, model.pairings) { model.knownComputerEntries(hosts) }
    // Chat owns its scope. The root's picker never changes the Threads tab's selection.
    val selected = hostId ?: selection?.takeIf { id -> known.any { it.id == id } }
    val sources = known.filter { hostId == null || it.id == hostId }
    val ids = sources.map { it.id }
    val loaded = preloadedPlans != null || ids.any { docsByHost[it]?.loaded == true }
    val supported = loaded || sources.any { it.snapshot?.capabilities?.documents == true }
    val waiting = sources.any { it.snapshot == null } || (hostId != null && sources.isEmpty())
    val ready =
        sources.filter {
            preloadedPlans == null &&
                it.hasCurrentSnapshot &&
                it.snapshot?.capabilities?.documents == true &&
                effectiveHostConnection(it.id, connection, hostConnections, pairingStatuses) ==
                    ConnectionState.Open
        }
    val failed = ready.filter { docsByHost[it.id]?.error != null }
    for (source in ready) key(source.id) {
        LaunchedEffect(source.syncGeneration) { model.docs.refresh(model.store, source.id) }
    }
    fun refreshIfReady() {
        if (preloadedPlans != null) return
        for (source in sources) {
            if (source in ready) scope.launch { model.docs.refresh(model.store, source.id) }
            else if (!source.hasCurrentSnapshot) model.store.resync(source.id)
        }
    }

    val large = LocalDensity.current.fontScale >= 1.5f
    val gridState = rememberRootGridState(onHeaderScrolled)
    // Preview arrivals do not invalidate the merged and sorted list.
    val rows =
        ids.map {
            if (segment == DocSegment.Plans) docsByHost[it]?.plans else docsByHost[it]?.briefs
        }
    val live =
        ready
            .filter {
                docsByHost[it.id]?.let { state ->
                    state.listedGeneration == it.syncGeneration && state.error == null
                } == true
            }
            .mapTo(mutableSetOf()) { it.id }
    val listed =
        remember(segment, ids, rows, preloadedPlans, preloadedBriefs, selected, live) {
            if (preloadedPlans != null) {
                val id = selected.orEmpty()
                mapOf(id to HostDocsState(preloadedPlans, preloadedBriefs.orEmpty()))
                    .listedDocs(listOf(id), segment)
            } else
                docsByHost.listedDocs(ids, segment, live).filter {
                    selected == null || it.owner == selected
                }
        }
    val cards =
        remember(listed, segment, filter, marks) {
            if (segment == DocSegment.Plans) listed else listed.filter { marks.shows(filter, it) }
        }
    val fallback = stringResource(R.string.docs_other_computer)
    fun name(id: String): String =
        known.ownerHostName(id, pairedName = model.pairingFor(id)?.hostName) ?: fallback

    Refreshable(onRefresh = ::refreshIfReady) {
        LazyVerticalGrid(
            columns = GridCells.Adaptive(minSize = if (large) 300.dp else 150.dp),
            modifier = Modifier.fillMaxSize().testTag("docs-grid"),
            state = gridState,
            contentPadding =
                PaddingValues(
                    start = RiverPilotMetrics.pageMargin,
                    top = 8.dp,
                    end = RiverPilotMetrics.pageMargin,
                    bottom = bottomClearance,
                ),
            horizontalArrangement = Arrangement.spacedBy(14.dp),
            verticalArrangement = Arrangement.spacedBy(22.dp),
        ) {
            item(key = "header", span = { GridItemSpan(maxLineSpan) }) {
                Column(Modifier.fillMaxWidth()) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            stringResource(R.string.tab_docs),
                            modifier =
                                Modifier.weight(1f).padding(top = 2.dp, bottom = 10.dp).semantics {
                                    heading()
                                },
                            style = MaterialTheme.typography.headlineLarge,
                            color = RiverPilotPalette.ink,
                        )
                        if (hostId == null && known.size > 1 && preloadedPlans == null) {
                            DocsPicker(known, selected, ::name) { selection = it }
                        }
                    }
                    if (supported) {
                        DocsSegmentSwitch(segment = segment, onChange = { segment = it })
                        if (segment == DocSegment.Briefs && listed.isNotEmpty()) {
                            Row(
                                Modifier.horizontalScroll(rememberScrollState()).selectableGroup(),
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                for (option in BriefFilter.entries) {
                                    val label =
                                        when (option) {
                                            BriefFilter.All -> R.string.docs_filter_all
                                            BriefFilter.Unread -> R.string.docs_filter_unread
                                            BriefFilter.Archived -> R.string.docs_filter_archived
                                        }
                                    val count =
                                        remember(listed, marks, option) {
                                            listed.count { marks.shows(option, it) }
                                        }
                                    FilterChip(
                                        filter == option,
                                        { filter = option },
                                        { Text(stringResource(label, count)) },
                                        modifier = Modifier.testTag("brief-filter-$option"),
                                    )
                                }
                            }
                        }
                        for (source in failed) {
                            TextButton(
                                onClick = {
                                    scope.launch { model.docs.refresh(model.store, source.id) }
                                },
                                modifier = Modifier.testTag("docs-error"),
                            ) {
                                Text(stringResource(R.string.docs_retry_computer, name(source.id)))
                            }
                        }
                    }
                }
            }
            when {
                (!supported && waiting) || (supported && !loaded && ready.isEmpty()) -> {
                    item(key = "waiting", span = { GridItemSpan(maxLineSpan) }) {
                        Unavailable(
                            title = stringResource(R.string.docs_loading),
                            modifier =
                                Modifier.fillMaxWidth()
                                    .padding(top = 48.dp)
                                    .testTag("docs-waiting"),
                            description = stringResource(R.string.docs_waiting),
                        )
                    }
                }
                !supported && sources.isNotEmpty() -> {
                    item(key = "unsupported", span = { GridItemSpan(maxLineSpan) }) {
                        Unavailable(
                            title = stringResource(R.string.docs_update_title),
                            modifier =
                                Modifier.fillMaxWidth()
                                    .padding(top = 48.dp)
                                    .testTag("docs-unsupported"),
                            description = stringResource(R.string.docs_update_body),
                        )
                    }
                }
                !supported -> {
                    item(key = "no-computer", span = { GridItemSpan(maxLineSpan) }) {
                        Unavailable(
                            title = stringResource(R.string.docs_no_computer_title),
                            modifier =
                                Modifier.fillMaxWidth()
                                    .padding(top = 48.dp)
                                    .testTag("docs-no-computer"),
                            description = stringResource(R.string.docs_no_computer_body),
                        )
                    }
                }
                cards.isEmpty() &&
                    ready.any { docsByHost[it.id]?.loaded != true && it !in failed } -> {
                    item(key = "loading", span = { GridItemSpan(maxLineSpan) }) {
                        Row(
                            Modifier.fillMaxWidth().padding(top = 60.dp).testTag("docs-loading"),
                            horizontalArrangement =
                                Arrangement.spacedBy(10.dp, Alignment.CenterHorizontally),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            Text(
                                stringResource(R.string.docs_loading),
                                style = MaterialTheme.typography.bodyMedium,
                                color = RiverPilotPalette.muted,
                            )
                        }
                    }
                }
                cards.isEmpty() && failed.isEmpty() -> {
                    item(key = "empty-${segment.name}", span = { GridItemSpan(maxLineSpan) }) {
                        if (listed.isEmpty()) DocsEmpty(segment)
                        else {
                            val message =
                                when (filter) {
                                    BriefFilter.All -> R.string.docs_all_archived
                                    BriefFilter.Unread -> R.string.docs_all_read
                                    BriefFilter.Archived -> R.string.docs_no_archived
                                }
                            Text(
                                stringResource(message),
                                Modifier.fillMaxWidth().padding(top = 36.dp),
                                textAlign = TextAlign.Center,
                            )
                        }
                    }
                }
                else -> {
                    items(cards, key = { "${segment.name}-${it.key}" }) { doc ->
                        val source = doc.ref.host
                        val card = doc.card
                        val preview =
                            preloadedPreviews[card.id]
                                ?: docsByHost[source]?.preview(segment, card.version)
                        ready
                            .firstOrNull { it.id == source }
                            ?.let {
                                LaunchedEffect(source, segment, card.version, it.syncGeneration) {
                                    model.docs.loadPreview(model.store, source, segment, card)
                                }
                            }
                        val brief = segment == DocSegment.Briefs
                        val prefix = if (brief) "brief" else "plan"
                        val archived = brief && marks.archived(doc)
                        val unread = brief && marks.unread(doc)
                        DocCardView(
                            card = card,
                            preview = preview,
                            computer =
                                if (selected == null && (known.size > 1 || doc.owner != source))
                                    name(doc.owner)
                                else null,
                            unread = unread && !archived,
                            actions =
                                if (brief) ({ BriefActions(doc, unread, archived, model) })
                                else null,
                            onClick = {
                                if (source.isNotEmpty()) {
                                    if (brief) {
                                        model.openBrief(source, card.id, cards.map { it.ref })
                                    } else model.openPlan(source, card.id, doc.owner)
                                }
                            },
                            modifier = Modifier.testTag("$prefix-${card.id}"),
                        )
                    }
                }
            }
        }
    }
}

/** Badge the last known lists without subscribing the dock to each preview. */
@Composable
internal fun unreadBriefCount(model: AppModel, hosts: List<HostState>): Int {
    // Fill the badge before the first visit. Docs and Search refresh their own lists.
    if (model.selectedTab != AppTab.Docs && model.selectedTab != AppTab.Search) {
        for (host in hosts) key(host.id) {
            if (host.hasCurrentSnapshot && host.snapshot?.capabilities?.documents == true) {
                LaunchedEffect(host.syncGeneration) {
                    if (model.docs.state(host.id).listedGeneration != host.syncGeneration) {
                        model.docs.refresh(model.store, host.id)
                    }
                }
            }
        }
    }
    val docs = model.docs.hosts.collectAsStateWithLifecycle()
    val marks by model.docs.marks.collectAsStateWithLifecycle()
    val ids = hosts.map { it.id }
    val lists by
        remember(docs, ids) {
            derivedStateOf {
                ids.associateWith { HostDocsState(briefs = docs.value[it]?.briefs.orEmpty()) }
            }
        }
    val live =
        hosts
            .filter { host ->
                host.hasCurrentSnapshot &&
                    docs.value[host.id]?.let {
                        it.error == null && it.listedGeneration == host.syncGeneration
                    } == true
            }
            .mapTo(mutableSetOf()) { it.id }
    val briefs = remember(lists, live) { lists.listedDocs(ids, DocSegment.Briefs, live) }
    return remember(briefs, marks) { briefs.count { marks.shows(BriefFilter.Unread, it) } }
}

@Composable
private fun DocsPicker(
    hosts: List<HostState>,
    selected: String?,
    name: (String) -> String,
    choose: (String?) -> Unit,
) {
    val all = stringResource(R.string.sidebar_all_computers)
    var open by remember { mutableStateOf(false) }
    Box {
        TextButton(
            onClick = { open = true },
            modifier = Modifier.testTag("docs-computer").widthIn(max = 190.dp),
        ) {
            Text(
                selected?.let(name) ?: all,
                Modifier.weight(1f, fill = false),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Icon(Icons.Filled.KeyboardArrowDown, null)
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            DropdownMenuItem(
                text = { Text(all) },
                onClick = {
                    open = false
                    choose(null)
                },
                modifier = Modifier.testTag("docs-computer-all"),
            )
            for (host in hosts) {
                DropdownMenuItem(
                    text = { Text(name(host.id)) },
                    onClick = {
                        open = false
                        choose(host.id)
                    },
                    modifier = Modifier.testTag("docs-computer-${host.id}"),
                )
            }
        }
    }
}

@Composable
private fun BriefActions(doc: ListedDoc, unread: Boolean, archived: Boolean, model: AppModel) {
    var open by remember(doc.key) { mutableStateOf(false) }
    Box {
        IconButton(
            onClick = { open = true },
            modifier = Modifier.testTag("brief-actions-${doc.key}"),
        ) {
            Icon(Icons.Filled.MoreVert, stringResource(R.string.docs_brief_actions, doc.card.title))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            DropdownMenuItem(
                text = {
                    Text(
                        stringResource(
                            if (unread) R.string.conversation_mark_read
                            else R.string.conversation_mark_unread
                        )
                    )
                },
                onClick = {
                    open = false
                    model.docs.toggleRead(doc)
                },
                modifier = Modifier.testTag("brief-toggle-read"),
            )
            DropdownMenuItem(
                text = {
                    Text(
                        stringResource(
                            if (archived) R.string.docs_unarchive else R.string.docs_archive
                        )
                    )
                },
                onClick = {
                    open = false
                    model.docs.toggleArchive(doc)
                },
                modifier = Modifier.testTag("brief-toggle-archive"),
            )
        }
    }
}

@Composable
private fun rememberRootGridState(onHeaderScrolled: (Boolean) -> Unit): LazyGridState {
    val state = rememberLazyGridState()
    val threshold = with(LocalDensity.current) { 96.dp.roundToPx() }
    val scrolled by
        remember(state, threshold) {
            derivedStateOf {
                state.firstVisibleItemIndex > 0 || state.firstVisibleItemScrollOffset > threshold
            }
        }
    LaunchedEffect(scrolled) { onHeaderScrolled(scrolled) }
    return state
}

/** Plans / Briefs segmented switch. */
@Composable
private fun DocsSegmentSwitch(segment: DocSegment, onChange: (DocSegment) -> Unit) {
    Box(Modifier.fillMaxWidth()) {
        Spacer(
            Modifier.matchParentSize()
                .padding(vertical = 4.dp)
                .background(RiverPilotPalette.primaryText.copy(alpha = 0.07f), CircleShape)
        )
        Row(
            Modifier.fillMaxWidth()
                .height(IntrinsicSize.Min)
                .padding(horizontal = 3.dp)
                .selectableGroup(),
            horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            val slot = Modifier.weight(1f).fillMaxHeight()
            DocsSegmentOption(
                label = stringResource(R.string.docs_plans),
                selected = segment == DocSegment.Plans,
                modifier = slot.testTag("docs-plans"),
                onClick = { onChange(DocSegment.Plans) },
            )
            DocsSegmentOption(
                label = stringResource(R.string.docs_briefs),
                selected = segment == DocSegment.Briefs,
                modifier = slot.testTag("docs-briefs"),
                onClick = { onChange(DocSegment.Briefs) },
            )
        }
    }
}

@Composable
private fun DocsSegmentOption(
    label: String,
    selected: Boolean,
    modifier: Modifier,
    onClick: () -> Unit,
) {
    val interactions = remember { MutableInteractionSource() }
    val selectedAlpha by
        animateFloatAsState(
            if (selected) 1f else 0f,
            animationSpec = MaterialTheme.motionScheme.fastEffectsSpec(),
            label = "Selected docs segment",
        )
    val ink = RiverPilotPalette.primaryText
    Box(
        modifier
            .heightIn(min = RiverPilotMetrics.touchTarget)
            .selectable(
                selected = selected,
                interactionSource = interactions,
                indication = null,
                role = Role.RadioButton,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        val capsule = Modifier.matchParentSize().padding(vertical = 7.dp)
        Spacer(
            capsule
                .graphicsLayer { alpha = selectedAlpha }
                .dropShadow(
                    CircleShape,
                    Shadow(3.dp, Color.Black.copy(alpha = 0.1f), offset = DpOffset(0.dp, 1.dp)),
                )
                .background(RiverPilotPalette.card, CircleShape)
        )
        Spacer(capsule.clip(CircleShape).indication(interactions, ripple()))
        Text(
            label,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 7.dp),
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
            color = if (selected) ink else RiverPilotPalette.muted,
            textAlign = TextAlign.Center,
        )
    }
}

/** What Docs shows before there are any: a page drawn as one would look, and what lives here. */
@Composable
private fun DocsEmpty(segment: DocSegment) {
    val title =
        stringResource(
            if (segment == DocSegment.Plans) R.string.docs_empty_plans_title
            else R.string.docs_empty_briefs_title
        )
    val detail =
        stringResource(
            if (segment == DocSegment.Plans) R.string.docs_empty_plans_body
            else R.string.docs_empty_briefs_body
        )
    Column(
        Modifier.fillMaxWidth().padding(top = 64.dp).testTag("docs-empty"),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Column(
            Modifier.widthIn(max = 290.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            DocsSketch(segment, Modifier.padding(bottom = 16.dp))
            Text(
                title,
                modifier = Modifier.semantics { heading() },
                style = MaterialTheme.typography.titleLarge,
                color = RiverPilotPalette.ink,
                textAlign = TextAlign.Center,
            )
            Text(
                detail,
                style = MaterialTheme.typography.bodyMedium,
                color = RiverPilotPalette.muted,
                textAlign = TextAlign.Center,
            )
        }
    }
}

/** A plan's checked steps, or a brief's paragraphs, on a sheet with another behind it. */
@Composable
private fun DocsSketch(segment: DocSegment, modifier: Modifier = Modifier) {
    val sheetShape = RoundedCornerShape(14.dp)
    val cardColor = RiverPilotPalette.card
    val borderColor = RiverPilotPalette.border
    val titleLineColor = RiverPilotPalette.primaryText.copy(alpha = 0.75f)
    val bodyLineColor = RiverPilotPalette.primaryText.copy(alpha = 0.14f)

    Box(
        modifier.height(168.dp).fillMaxWidth().clearAndSetSemantics {},
        contentAlignment = Alignment.Center,
    ) {
        // Sheet behind.
        Box(
            Modifier.size(width = 128.dp, height = 148.dp)
                .offset(x = 15.dp, y = 3.dp)
                .graphicsLayer {
                    rotationZ = 7f
                    alpha = 0.6f
                }
                .shadow(
                    6.dp,
                    sheetShape,
                    clip = false,
                    ambientColor = Color.Black.copy(alpha = 0.12f),
                    spotColor = Color.Black.copy(alpha = 0.12f),
                )
                .background(cardColor, sheetShape)
                .border(1.dp, borderColor, sheetShape)
        )
        // Sheet in front.
        Box(
            Modifier.size(width = 128.dp, height = 148.dp)
                .graphicsLayer { rotationZ = -3f }
                .shadow(
                    8.dp,
                    sheetShape,
                    clip = false,
                    ambientColor = Color.Black.copy(alpha = 0.14f),
                    spotColor = Color.Black.copy(alpha = 0.14f),
                )
                .background(cardColor, sheetShape)
                .border(1.dp, borderColor, sheetShape)
                .padding(16.dp),
            contentAlignment = Alignment.TopStart,
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(13.dp)) {
                Spacer(
                    Modifier.size(width = 62.dp, height = 7.dp)
                        .background(titleLineColor, CircleShape)
                )
                if (segment == DocSegment.Plans) {
                    SketchStep("completed", 66.dp, bodyLineColor)
                    SketchStep("completed", 50.dp, bodyLineColor)
                    SketchStep("in_progress", 70.dp, bodyLineColor)
                    SketchStep("pending", 42.dp, bodyLineColor)
                } else {
                    SketchParagraph(listOf(96.dp, 88.dp, 60.dp), bodyLineColor)
                    SketchParagraph(listOf(92.dp, 96.dp, 40.dp), bodyLineColor)
                }
            }
        }
    }
}

@Composable
private fun SketchStep(status: String, lineWidth: Dp, lineColor: Color) {
    Row(
        Modifier.height(12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        DocStepIcon(status = status, size = 13.dp)
        Spacer(Modifier.size(width = lineWidth, height = 5.dp).background(lineColor, CircleShape))
    }
}

@Composable
private fun SketchParagraph(widths: List<Dp>, lineColor: Color) {
    Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
        for (width in widths) {
            Spacer(Modifier.size(width = width, height = 5.dp).background(lineColor, CircleShape))
        }
    }
}

/** A document in the Docs grid: its page as it starts, then its thread, progress and timestamp. */
@Composable
private fun DocCardView(
    card: DocCard,
    preview: DocPreview?,
    computer: String?,
    unread: Boolean,
    actions: (@Composable () -> Unit)?,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val changed = messageAge(card.at, sidebar = true)
    val progress = card.progress
    val statusWords =
        when {
            card.completed -> stringResource(R.string.docs_done)
            progress != null && progress.total > 0 ->
                stringResource(R.string.docs_progress, progress.done, progress.total)
            else -> null
        }
    val statusKind =
        when {
            card.completed -> "completed"
            progress != null && progress.total > 0 -> "in_progress"
            else -> null
        }
    val statusColor = if (card.completed) RiverPilotPalette.success else RiverPilotPalette.muted
    val accessibilityLabel =
        listOfNotNull(card.title, card.thread, computer, statusWords, changed).joinToString(", ")
    val unreadLabel = stringResource(R.string.sidebar_unread)

    Column(
        modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onClick).semantics(
            mergeDescendants = true
        ) {
            contentDescription = accessibilityLabel
            if (unread) stateDescription = unreadLabel
        },
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        DocCardPage(
            title = card.title,
            preview = preview,
            bold = actions == null || unread,
            modifier =
                Modifier.fillMaxWidth()
                    .height(196.dp)
                    .padding(bottom = 7.dp)
                    .clearAndSetSemantics {},
        )
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (unread) {
                Spacer(
                    Modifier.padding(end = 5.dp)
                        .size(8.dp)
                        .background(RiverPilotPalette.unread, CircleShape)
                )
            }
            Column(Modifier.weight(1f)) {
                Text(
                    card.thread ?: card.title,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = if (unread) FontWeight.Bold else FontWeight.Medium,
                    color = RiverPilotPalette.ink,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (computer != null)
                    Text(
                        computer,
                        style = MaterialTheme.typography.bodySmall,
                        color = RiverPilotPalette.muted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
            }
            actions?.invoke()
        }
        if (statusWords != null || changed != null) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (statusKind != null && statusWords != null) {
                    DocStepIcon(status = statusKind, size = 11.dp, colorOverride = statusColor)
                    Text(
                        statusWords,
                        style = MaterialTheme.typography.bodySmall,
                        color = statusColor,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (changed != null) {
                    Text(
                        if (statusWords == null) changed else "· $changed",
                        style = MaterialTheme.typography.bodySmall,
                        color = RiverPilotPalette.muted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

/** Print at a page's scale: its size is the drawing's, fading cleanly at its foot. */
@Composable
private fun DocCardPage(
    title: String,
    preview: DocPreview?,
    bold: Boolean,
    modifier: Modifier = Modifier,
) {
    val pageShape = RoundedCornerShape(14.dp)
    val ink = RiverPilotPalette.ink
    val muted = RiverPilotPalette.muted
    val placeholder = RiverPilotPalette.primaryText.copy(alpha = 0.08f)

    Box(
        modifier
            .shadow(
                elevation = 4.dp,
                shape = pageShape,
                clip = false,
                ambientColor = Color.Black.copy(alpha = 0.06f),
                spotColor = Color.Black.copy(alpha = 0.06f),
            )
            .clip(pageShape)
            .background(RiverPilotPalette.card, pageShape)
            .border(1.dp, RiverPilotPalette.border, pageShape)
    ) {
        Column(
            Modifier.fillMaxSize()
                .graphicsLayer(compositingStrategy = CompositingStrategy.Offscreen)
                .drawWithContent {
                    drawContent()
                    drawRect(
                        brush =
                            Brush.verticalGradient(
                                0f to Color.Black,
                                0.74f to Color.Black,
                                0.98f to Color.Transparent,
                                1f to Color.Transparent,
                            ),
                        blendMode = BlendMode.DstIn,
                    )
                }
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                title,
                fontSize = 11.sp,
                lineHeight = 14.sp,
                fontWeight = if (bold) FontWeight.Bold else FontWeight.Medium,
                color = ink,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(bottom = 1.dp),
            )
            if (preview != null) {
                for (step in preview.steps) {
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                        verticalAlignment = Alignment.Top,
                    ) {
                        Box(Modifier.padding(top = 1.dp)) {
                            DocStepIcon(status = step.status, size = 10.dp)
                        }
                        Text(
                            step.content,
                            fontSize = 9.sp,
                            lineHeight = 12.sp,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            color = if (step.status == "completed") muted else ink,
                        )
                    }
                }
                for (line in preview.lines) {
                    Text(
                        line.text,
                        fontSize = 9.sp,
                        lineHeight = 12.sp,
                        fontWeight = if (line.heading) FontWeight.SemiBold else FontWeight.Normal,
                        color = ink.copy(alpha = if (line.heading) 1f else 0.8f),
                    )
                }
            } else {
                for (fraction in listOf(0.95f, 0.8f, 0.9f, 0.5f)) {
                    Spacer(
                        Modifier.fillMaxWidth(fraction * 0.72f)
                            .height(5.dp)
                            .background(placeholder, CircleShape)
                    )
                }
            }
        }
    }
}

/** How a plan's step is marked, on its card, in the empty sketch, and in the plan detail. */
@Composable
internal fun DocStepIcon(status: String?, size: Dp, colorOverride: Color? = null) {
    val color =
        colorOverride
            ?: when (status) {
                "completed" -> RiverPilotPalette.success
                "in_progress" -> RiverPilotPalette.ink
                else -> RiverPilotPalette.muted
            }
    val checkInk = RiverPilotPalette.card
    Canvas(Modifier.size(size)) {
        val r = this.size.minDimension / 2f
        val stroke = (r * 0.28f).coerceAtLeast(1.2f)
        when (status) {
            "completed" -> {
                drawCircle(color = color, radius = r)
                val check =
                    Path().apply {
                        moveTo(this@Canvas.size.width * 0.28f, this@Canvas.size.height * 0.52f)
                        lineTo(this@Canvas.size.width * 0.44f, this@Canvas.size.height * 0.68f)
                        lineTo(this@Canvas.size.width * 0.73f, this@Canvas.size.height * 0.34f)
                    }
                drawPath(
                    check,
                    color = checkInk,
                    style = Stroke(width = stroke, cap = StrokeCap.Round, join = StrokeJoin.Round),
                )
            }
            "in_progress" -> {
                drawCircle(
                    color = color,
                    radius = r - stroke / 2f,
                    style =
                        Stroke(
                            width = stroke,
                            pathEffect =
                                PathEffect.dashPathEffect(floatArrayOf(r * 0.55f, r * 0.42f)),
                        ),
                )
                drawCircle(color = color, radius = r * 0.34f)
            }
            "cancelled" -> {
                drawCircle(color = color, radius = r - stroke / 2f, style = Stroke(width = stroke))
                val inset = this.size.minDimension * 0.31f
                drawLine(
                    color,
                    Offset(inset, inset),
                    Offset(this.size.width - inset, this.size.height - inset),
                    strokeWidth = stroke,
                    cap = StrokeCap.Round,
                )
                drawLine(
                    color,
                    Offset(this.size.width - inset, inset),
                    Offset(inset, this.size.height - inset),
                    strokeWidth = stroke,
                    cap = StrokeCap.Round,
                )
            }
            else -> {
                drawCircle(color = color, radius = r - stroke / 2f, style = Stroke(width = stroke))
            }
        }
    }
}

/** Full-screen Plan reader pushed onto the Docs tab stack. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PlanDetailScreen(
    model: AppModel,
    hostId: String,
    planId: String,
    onBack: () -> Unit,
    preloaded: PlanDetail? = null,
) {
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
    val pairingStatuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val host = remember(hosts, hostId) { hosts.firstOrNull { it.id == hostId } }
    val hostReady =
        host != null &&
            host.hasCurrentSnapshot &&
            effectiveHostConnection(host.id, connection, hostConnections, pairingStatuses) ==
                ConnectionState.Open
    val unsupported = host?.snapshot != null && host.snapshot?.capabilities?.documents != true

    var detail by remember(hostId, planId, preloaded) { mutableStateOf(preloaded) }
    var loading by remember(hostId, planId, preloaded) { mutableStateOf(preloaded == null) }
    var error by remember(hostId, planId) { mutableStateOf<String?>(null) }
    var retryToken by remember(hostId, planId) { mutableIntStateOf(0) }

    val docs by model.docs.hosts.collectAsStateWithLifecycle()
    val attempt = docs[hostId]?.builds?.get(planId)
    val starting = attempt?.status == BuildAttempt.Status.Starting
    var verified by
        remember(
            hostId,
            planId,
            preloaded,
            hostReady,
            unsupported,
            host?.syncGeneration,
            attempt,
            retryToken,
        ) {
            mutableStateOf(false)
        }
    var refreshing by remember(hostId, planId) { mutableStateOf(false) }
    LaunchedEffect(
        hostId,
        planId,
        attempt,
        preloaded,
        hostReady,
        unsupported,
        host?.syncGeneration,
        retryToken,
    ) {
        if (preloaded != null) {
            detail = preloaded
            loading = false
            error = null
            return@LaunchedEffect
        }
        if (unsupported) {
            loading = false
            error = "Plans & Briefs require a newer River Pilot on your computer."
            return@LaunchedEffect
        }
        if (!hostReady) {
            if (detail == null) {
                loading = true
                error = null
            }
            return@LaunchedEffect
        }
        if (starting) return@LaunchedEffect
        if (detail == null) loading = true
        error = null
        refreshing = true
        try {
            val matches = model.docs.state(hostId).plans.filter { it.id == planId }
            val listed =
                matches.firstOrNull { (it.host ?: hostId) == hostId } ?: matches.singleOrNull()
            val owner = (model.currentRoute as? AppRoute.Plan)?.owner ?: listed?.host ?: hostId
            check(matches.isEmpty() || (listed != null && (listed.host ?: hostId) == owner))
            val result = model.store.plan(hostId, planId)
            check(result.id == planId && (result.host ?: hostId) == owner)
            detail = result
            verified = true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (detail == null) {
                error = "Could not load plan."
            }
        } finally {
            refreshing = false
        }
        loading = false
    }

    Scaffold(
        bottomBar = {
            val plan = detail
            if (plan != null && preloaded == null && !unsupported) {
                val target =
                    if (verified && hostReady)
                        model.docs.buildTarget(model.store, hostId, host.syncGeneration, plan)
                    else null
                PlanBuildBar(
                    model,
                    plan,
                    target,
                    attempt,
                    host?.name,
                    hostReady,
                    host?.snapshot?.capabilities?.buildPlan == true,
                    refreshing,
                    plan.isBuilding(host),
                    host
                        ?.takeIf { verified && plan.threadId in it.snapshot?.owned.orEmpty() }
                        ?.let(plan::buildBlock),
                    onReload = { retryToken++ },
                )
            }
        },
        containerColor = RiverPilotPalette.page,
        contentColor = RiverPilotPalette.ink,
        topBar = {
            CenterAlignedTopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = RiverPilotPalette.page),
                expandedHeight = RiverPilotMetrics.topBarHeight,
                title = {
                    Text(
                        detail?.title ?: stringResource(R.string.docs_plan_title),
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onBack, modifier = Modifier.testTag("doc-back")) {
                        Icon(
                            Icons.AutoMirrored.Filled.ArrowBack,
                            stringResource(R.string.docs_back),
                        )
                    }
                },
            )
        },
    ) { padding ->
        Box(
            Modifier.fillMaxSize()
                .padding(padding)
                .consumeWindowInsets(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = RiverPilotMetrics.pageMargin, vertical = 16.dp)
        ) {
            when {
                loading -> {
                    CircularProgressIndicator(
                        Modifier.align(Alignment.TopCenter).padding(top = 24.dp)
                    )
                }
                error != null -> {
                    Column(
                        Modifier.fillMaxWidth().testTag("doc-detail-error"),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            error!!,
                            color = RiverPilotPalette.error,
                            style = MaterialTheme.typography.bodyMedium,
                        )
                        TextButton(onClick = { retryToken += 1 }) {
                            Text(stringResource(R.string.inbox_retry))
                        }
                    }
                }
                detail != null -> {
                    val plan = detail!!
                    val content: @Composable () -> Unit = {
                        Column(
                            Modifier.fillMaxWidth().testTag("plan-detail"),
                            verticalArrangement = Arrangement.spacedBy(16.dp),
                        ) {
                            plan.title
                                ?.takeIf { it.isNotBlank() }
                                ?.let { title ->
                                    Text(
                                        title,
                                        modifier = Modifier.semantics { heading() },
                                        style = MaterialTheme.typography.headlineMedium,
                                        fontWeight = FontWeight.Bold,
                                    )
                                }
                            plan.revision?.let {
                                Caption(
                                    listOfNotNull("Revision $it", host?.name).joinToString(" · ")
                                )
                            }
                            plan.threadId
                                ?.takeIf { it in host?.snapshot?.owned.orEmpty() }
                                ?.let { thread ->
                                    TextButton(
                                        onClick = { model.open(ThreadKey(hostId, thread)) }
                                    ) {
                                        Text(
                                            plan.threadTitle
                                                ?: host?.thread(thread)?.title
                                                ?: "Open thread"
                                        )
                                    }
                                }
                            (if (plan.isBuilding(host)) "building" else plan.state)
                                ?.takeIf { it.isNotBlank() }
                                ?.let { state ->
                                    val completed = state == "completed"
                                    Text(
                                        state.replaceFirstChar { it.uppercase() },
                                        modifier =
                                            Modifier.background(
                                                    if (completed)
                                                        RiverPilotPalette.success.copy(
                                                            alpha = 0.15f
                                                        )
                                                    else
                                                        RiverPilotPalette.primaryText.copy(
                                                            alpha = 0.07f
                                                        ),
                                                    CircleShape,
                                                )
                                                .padding(horizontal = 10.dp, vertical = 4.dp),
                                        style = MaterialTheme.typography.labelMedium,
                                        color =
                                            if (completed) RiverPilotPalette.success
                                            else RiverPilotPalette.ink,
                                    )
                                }
                            plan.summary
                                ?.takeIf { it.isNotBlank() }
                                ?.let { summary -> SelectionContainer { MarkdownView(summary) } }
                            plan.todos
                                ?.takeIf { it.isNotEmpty() }
                                ?.let { todos ->
                                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                        Text(
                                            stringResource(R.string.docs_tasks_heading),
                                            style = MaterialTheme.typography.titleMedium,
                                            modifier = Modifier.semantics { heading() },
                                        )
                                        for (task in todos) {
                                            val cancelled = task.status == "cancelled"
                                            Row(
                                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                                                verticalAlignment = Alignment.Top,
                                            ) {
                                                Box(Modifier.padding(top = 3.dp)) {
                                                    DocStepIcon(status = task.status, size = 15.dp)
                                                }
                                                Text(
                                                    task.content,
                                                    style =
                                                        MaterialTheme.typography.bodyMedium.copy(
                                                            textDecoration =
                                                                if (cancelled)
                                                                    TextDecoration.LineThrough
                                                                else TextDecoration.None
                                                        ),
                                                    color =
                                                        if (cancelled) RiverPilotPalette.muted
                                                        else RiverPilotPalette.ink,
                                                )
                                            }
                                        }
                                    }
                                }
                            plan.text
                                ?.takeIf { it.isNotBlank() }
                                ?.let { body ->
                                    HorizontalDivider(color = RiverPilotPalette.border)
                                    SelectionContainer { MarkdownView(body) }
                                }
                        }
                    }
                    val threadId = plan.threadId
                    if (threadId != null) {
                        ThreadLinks(model, ThreadKey(hostId, threadId), content)
                    } else {
                        content()
                    }
                }
            }
        }
    }
}

@Composable
private fun PlanBuildBar(
    model: AppModel,
    plan: PlanDetail,
    target: PlanBuild?,
    attempt: BuildAttempt?,
    computer: String?,
    ready: Boolean,
    capable: Boolean,
    refreshing: Boolean,
    building: Boolean,
    block: BuildBlock?,
    onReload: () -> Unit,
) {
    val starting = attempt?.status == BuildAttempt.Status.Starting
    val accepted =
        attempt?.status == BuildAttempt.Status.Accepted && attempt.target.revision == plan.revision
    val active = plan.state == "active" && !building
    if (!active && !starting && !accepted) return
    var confirming by remember(target, plan, attempt) { mutableStateOf(false) }
    Column(
        Modifier.fillMaxWidth().navigationBarsPadding().padding(pagePadding),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (active || starting) {
            Button(
                onClick = { confirming = true },
                enabled = target != null && !starting,
                modifier = Modifier.fillMaxWidth().testTag("plan-build"),
            ) {
                Text(if (starting) "Starting…" else "Build plan")
            }
        }
        val notice =
            when {
                starting -> null
                accepted -> "Build requested for revision ${plan.revision}."
                !ready -> "Reconnect to the computer to build this plan."
                !capable -> "Update River Pilot on the computer to build plans."
                refreshing -> "Checking the latest revision…"
                block == BuildBlock.Waiting -> stringResource(R.string.docs_build_waiting)
                block == BuildBlock.Busy -> stringResource(R.string.docs_build_busy)
                block == BuildBlock.Queued -> stringResource(R.string.docs_build_queued)
                block == BuildBlock.Inactive -> stringResource(R.string.docs_build_inactive)
                attempt?.status == BuildAttempt.Status.Unconfirmed &&
                    attempt.target.revision != plan.revision ->
                    "The plan changed. Review this revision before building."
                attempt?.status == BuildAttempt.Status.Unconfirmed ->
                    "Build not confirmed. Check the thread before trying again."
                target == null -> "Cannot verify the current plan and owner."
                else -> null
            }
        notice?.let { Caption(it, Modifier.testTag("plan-build-caption")) }
        if (
            target == null &&
                (block == null || block == BuildBlock.Unverified) &&
                !starting &&
                ready &&
                capable &&
                !refreshing &&
                !building
        ) {
            TextButton(onClick = onReload) { Text("Reload plan") }
        }
    }
    if (confirming && target != null) {
        AlertDialog(
            onDismissRequest = { confirming = false },
            title = { Text("Build plan") },
            text = {
                val owner =
                    model.store.host(target.owner.host)?.thread(target.owner.thread)?.title
                        ?: target.owner.thread
                Text(
                    "Start building “${plan.title ?: plan.id}” (revision ${target.revision}) in “$owner” on $computer?"
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        if (confirming) {
                            confirming = false
                            model.buildPlan(plan, target)
                        }
                    },
                    modifier = Modifier.testTag("plan-build-confirm"),
                ) {
                    Text("Start build")
                }
            },
            dismissButton = {
                TextButton(
                    onClick = { confirming = false },
                    modifier = Modifier.testTag("plan-build-cancel"),
                ) {
                    Text("Cancel")
                }
            },
        )
    }
}

/** Full-screen Brief reader pushed onto the Docs tab stack. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BriefDetailScreen(
    model: AppModel,
    hostId: String,
    briefId: String,
    onBack: () -> Unit,
    preloaded: BriefDetail? = null,
) {
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
    val pairingStatuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val host = remember(hosts, hostId) { hosts.firstOrNull { it.id == hostId } }
    val hostReady =
        host != null &&
            host.hasCurrentSnapshot &&
            effectiveHostConnection(host.id, connection, hostConnections, pairingStatuses) ==
                ConnectionState.Open
    val unsupported = host?.snapshot != null && host.snapshot?.capabilities?.documents != true

    val loadFailed = stringResource(R.string.docs_brief_load_failed)
    val route =
        (model.currentRoute as? AppRoute.Brief)?.takeIf { it.host == hostId && it.id == briefId }
    var detail by
        remember(route, hostId, briefId, preloaded) { mutableStateOf(preloaded ?: route?.lastRead) }
    var loading by remember(route, hostId, briefId, preloaded) { mutableStateOf(detail == null) }
    var error by remember(hostId, briefId) { mutableStateOf<String?>(null) }
    var retryToken by remember(hostId, briefId) { mutableIntStateOf(0) }

    LaunchedEffect(
        hostId,
        briefId,
        preloaded,
        hostReady,
        unsupported,
        host?.syncGeneration,
        retryToken,
    ) {
        if (preloaded != null) {
            detail = preloaded
            loading = false
            error = null
            return@LaunchedEffect
        }
        if (unsupported) {
            loading = false
            error = "Plans & Briefs require a newer River Pilot on your computer."
            return@LaunchedEffect
        }
        if (!hostReady) {
            if (detail == null) {
                loading = true
                error = null
            }
            return@LaunchedEffect
        }
        if (detail == null) loading = true
        error = null
        try {
            detail = model.docs.readBrief(model.store, hostId, briefId, route?.ref?.owner)
            route?.lastRead = detail
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (detail == null) error = loadFailed
        }
        loading = false
    }

    Scaffold(
        containerColor = RiverPilotPalette.page,
        contentColor = RiverPilotPalette.ink,
        topBar = {
            CenterAlignedTopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = RiverPilotPalette.page),
                expandedHeight = RiverPilotMetrics.topBarHeight,
                actions = { if (route != null) BriefNavigation(model, route.ref) },
                title = {
                    Text(
                        detail?.title ?: stringResource(R.string.docs_brief_title),
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onBack, modifier = Modifier.testTag("doc-back")) {
                        Icon(
                            Icons.AutoMirrored.Filled.ArrowBack,
                            stringResource(R.string.docs_back),
                        )
                    }
                },
            )
        },
    ) { padding ->
        Box(
            Modifier.fillMaxSize()
                .padding(padding)
                .consumeWindowInsets(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = RiverPilotMetrics.pageMargin, vertical = 16.dp)
        ) {
            when {
                loading -> {
                    CircularProgressIndicator(
                        Modifier.align(Alignment.TopCenter).padding(top = 24.dp)
                    )
                }
                error != null -> {
                    Column(
                        Modifier.fillMaxWidth().testTag("doc-detail-error"),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            error!!,
                            color = RiverPilotPalette.error,
                            style = MaterialTheme.typography.bodyMedium,
                        )
                        TextButton(onClick = { retryToken += 1 }) {
                            Text(stringResource(R.string.inbox_retry))
                        }
                    }
                }
                detail != null -> {
                    val brief = detail!!
                    val ownerId = brief.host ?: route?.ref?.owner ?: hostId
                    val listed =
                        model.docs.state(hostId).briefs.firstOrNull {
                            it.id == brief.id && (it.host ?: hostId) == ownerId
                        }
                    val computer = hosts.firstOrNull { it.id == ownerId }
                    val threadId = brief.threadId ?: listed?.threadId
                    val thread = threadId?.let { computer?.thread(it) }
                    val content: @Composable () -> Unit = {
                        Column(
                            Modifier.fillMaxWidth().testTag("brief-detail"),
                            verticalArrangement = Arrangement.spacedBy(16.dp),
                        ) {
                            Column {
                                val title =
                                    thread?.title ?: brief.threadTitle ?: listed?.threadTitle
                                if (!title.isNullOrBlank()) {
                                    if (threadId != null && thread != null) {
                                        TextButton(
                                            onClick = { model.open(ThreadKey(ownerId, threadId)) },
                                            modifier = Modifier.testTag("brief-owner"),
                                        ) {
                                            Text(title)
                                        }
                                    } else Caption(title)
                                }
                                val age = messageAge(brief.at ?: listed?.at)
                                Caption(
                                    listOfNotNull(
                                            hosts.ownerHostName(
                                                ownerId,
                                                threadId,
                                                model.pairingFor(ownerId)?.hostName,
                                            ) ?: stringResource(R.string.docs_other_computer),
                                            age?.let { stringResource(R.string.brief_updated, it) },
                                        )
                                        .joinToString(" · "),
                                    Modifier.testTag("brief-source"),
                                )
                            }
                            brief.title
                                ?.takeIf { it.isNotBlank() }
                                ?.let { title ->
                                    Text(
                                        title,
                                        modifier = Modifier.semantics { heading() },
                                        style = MaterialTheme.typography.headlineMedium,
                                        fontWeight = FontWeight.Bold,
                                    )
                                }
                            brief.summary
                                ?.takeIf { it.isNotBlank() }
                                ?.let { summary ->
                                    Text(
                                        summary,
                                        style = MaterialTheme.typography.bodyMedium,
                                        color = RiverPilotPalette.muted,
                                    )
                                }
                            key(hostId, briefId) { BriefBody(brief.html, brief.text) }
                            // The document supplies no controls. Only the owning computer's
                            // live snapshot can offer a question, using the thread's draft.
                            val owner = brief.threadId
                            val snapshot = computer?.snapshot
                            if (
                                computer?.hasCurrentSnapshot == true &&
                                    effectiveHostConnection(
                                        ownerId,
                                        connection,
                                        hostConnections,
                                        pairingStatuses,
                                    ) == ConnectionState.Open &&
                                    brief.id == briefId &&
                                    owner != null &&
                                    snapshot != null &&
                                    owner in snapshot.owned
                            ) {
                                for (item in snapshot.items) {
                                    if (
                                        item.threadId == owner &&
                                            item.kind == ItemKind.Question &&
                                            item.isPendingRequest &&
                                            !item.request?.questions.isNullOrEmpty()
                                    ) {
                                        key(ownerId, owner, item.id) {
                                            QuestionCard(item, ownerId, model.store, model.drafts)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (threadId != null) {
                        ThreadLinks(model, ThreadKey(ownerId, threadId), content)
                    } else {
                        content()
                    }
                }
            }
        }
    }
}
