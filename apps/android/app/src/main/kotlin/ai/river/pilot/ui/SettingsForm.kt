package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.Appearance
import ai.river.pilot.BuildConfig
import ai.river.pilot.PaletteChoice
import ai.river.pilot.R
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.IrohPath
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.ThreadGrouping
import ai.river.pilot.readingPercentRange
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlin.math.roundToInt

@Composable
internal fun SettingsForm(
    model: AppModel,
    modifier: Modifier,
    scroll: ScrollState,
    onAddComputer: () -> Unit,
    onAdvanced: () -> Unit,
    onLicenses: () -> Unit,
) {
    val pending by model.store.pending.collectAsStateWithLifecycle()
    SettingsFormContent(
        modifier = modifier,
        scroll = scroll,
        onAdvanced = onAdvanced,
        onLicenses = onLicenses,
        notice = model.notice,
        waiting = pending.values.sumOf { it.size },
        drafts = { DraftRecovery(model) },
        computers = { ComputersSection(model, onAddComputer) },
        alerts = { ThreadNotificationSettings(model) },
        updates = { UpdatesSettingsRows(model.updates) },
        appearance = model.appearance,
        onAppearance = model::chooseAppearance,
        pureBlack = model.pureBlack,
        onPureBlack = model::choosePureBlack,
        palette = model.palette,
        onPalette = model::choosePalette,
        readingPercent = model.readingPercent,
        onReadingPercent = model::chooseReadingPercent,
        showRequestPill = model.showRequestPill,
        onRequestPill = model::chooseRequestPill,
        foldIdleThreads = model.foldIdleThreads,
        onFoldIdleThreads = model::chooseFoldIdleThreads,
    )
}

@Composable
internal fun SettingsFormContent(
    modifier: Modifier,
    scroll: ScrollState,
    onAdvanced: () -> Unit,
    onLicenses: () -> Unit,
    notice: String?,
    waiting: Int,
    drafts: @Composable () -> Unit,
    computers: @Composable () -> Unit,
    alerts: @Composable () -> Unit,
    updates: @Composable () -> Unit,
    appearance: Appearance,
    onAppearance: (Appearance) -> Unit,
    pureBlack: Boolean,
    onPureBlack: (Boolean) -> Unit,
    palette: PaletteChoice,
    onPalette: (PaletteChoice) -> Unit,
    readingPercent: Int,
    onReadingPercent: (Int) -> Unit,
    showRequestPill: Boolean,
    onRequestPill: (Boolean) -> Unit,
    foldIdleThreads: Boolean,
    onFoldIdleThreads: (Boolean) -> Unit,
    appearanceInitiallyOpen: Boolean = false,
) {
    Column(
        modifier.fillMaxSize().verticalScroll(scroll).padding(horizontal = RiverPilotMetrics.pageMargin, vertical = 16.dp),
        verticalArrangement = Arrangement.spacedBy(24.dp),
    ) {
        drafts()
        if (notice != null) {
            SettingsSection {
                SettingsRow {
                    Text(notice, color = StatusColors.waiting, style = MaterialTheme.typography.bodyMedium)
                }
            }
        }
        computers()
        SettingsSection {
            SettingsRow(Modifier.clickable(role = Role.Button, onClick = onAdvanced)) {
                Column(Modifier.weight(1f)) {
                    Text(stringResource(R.string.settings_advanced))
                    Text(
                        stringResource(R.string.settings_advanced_detail),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    if (waiting > 0) {
                        Text(stringResource(R.string.settings_pending_count, waiting), style = MaterialTheme.typography.bodySmall)
                    }
                }
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        alerts()
        SettingsSection("Appearance") {
            AppearancePicker(appearance, onAppearance, appearanceInitiallyOpen)
            SettingsDivider()
            SettingsRow(
                Modifier.testTag("pure-black").toggleable(
                    value = pureBlack,
                    role = Role.Switch,
                    onValueChange = onPureBlack,
                ),
            ) {
                Column(Modifier.weight(1f)) {
                    Text(stringResource(R.string.settings_pure_black))
                    Text(
                        stringResource(R.string.settings_pure_black_detail),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Switch(checked = pureBlack, onCheckedChange = null)
            }
            SettingsDivider()
            PalettePicker(palette, pureBlack, onPalette)
            SettingsDivider()
            ReadingSizePicker(readingPercent, onReadingPercent)
        }
        SettingsSection(stringResource(R.string.tab_threads)) {
            SettingsRow(
                Modifier.testTag("settings-show-request-pill")
                    .toggleable(
                        value = showRequestPill,
                        role = Role.Switch,
                        onValueChange = onRequestPill,
                    )
            ) {
                Text(stringResource(R.string.sidebar_show_requests), Modifier.weight(1f))
                Switch(checked = showRequestPill, onCheckedChange = null)
            }
            SettingsDivider()
            SettingsRow(
                Modifier.testTag("fold-idle-threads")
                    .toggleable(
                        value = foldIdleThreads,
                        role = Role.Switch,
                        onValueChange = onFoldIdleThreads,
                    ),
            ) {
                Column(Modifier.weight(1f)) {
                    Text("Fold idle threads")
                    Text(
                        "Hides quiet threads unused for an hour once a group has more than four.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Switch(checked = foldIdleThreads, onCheckedChange = null)
            }
        }
        SettingsSection(stringResource(R.string.settings_about)) {
            SettingsValue("Version", BuildConfig.VERSION_NAME)
            SettingsDivider()
            updates()
            SettingsDivider()
            SettingsRow(Modifier.testTag("third-party-licenses").clickable(role = Role.Button, onClick = onLicenses)) {
                Text("Third-party licenses", Modifier.weight(1f))
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
internal fun SettingsSection(title: String? = null, footer: String? = null, content: @Composable () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (title != null) Text(
            title, Modifier.padding(start = 16.dp).semantics { heading() },
            style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant,
        )
        Surface(
            modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(16.dp),
            color = if (colors.surface.luminance() > 0.5f) colors.surfaceContainerLowest else colors.surfaceContainer,
            contentColor = colors.onSurface,
        ) { Column { content() } }
        if (footer != null) Text(footer, Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
    }
}

@Composable
internal fun SettingsRow(modifier: Modifier = Modifier, content: @Composable RowScope.() -> Unit) {
    Row(
        modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.touchTarget).padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp), content = content,
    )
}

@Composable
internal fun SettingsValue(label: String, value: String) {
    SettingsRow(Modifier.semantics(mergeDescendants = true) {}) {
        Text(label)
        Text(value, Modifier.weight(1f), color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.End)
    }
}

@Composable
internal fun SettingsDivider() = HorizontalDivider(Modifier.padding(start = 16.dp), thickness = Dp.Hairline)

/** An online computer can be reached through another computer while its own link is down. */
internal fun settingsConnectionType(paired: Boolean, directState: ConnectionState?, path: IrohPath.Kind?): Int = when {
    !paired || (directState != null && directState != ConnectionState.Open) -> R.string.settings_via_computer
    path == IrohPath.Kind.Relayed -> R.string.settings_relayed
    path == IrohPath.Kind.Direct -> R.string.settings_direct
    else -> R.string.settings_paired_directly
}

internal data class SettingsComputer(
    val id: String,
    val name: String,
    val state: ConnectionState,
    val online: Boolean,
    val lastSeen: Long,
    val activeThreads: Int?,
    val paired: Boolean,
    val directState: ConnectionState? = null,
    val path: IrohPath.Kind? = null,
    val canConnectDirectly: Boolean = false,
    val directError: String? = null,
)

@Composable
private fun ComputersSection(model: AppModel, onAddComputer: () -> Unit) {
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val statuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val connection by model.store.connection.collectAsStateWithLifecycle()
    val hostConnections by model.store.hostConnections.collectAsStateWithLifecycle()
    val paths by model.irohPaths.collectAsStateWithLifecycle()
    val entries = remember(hosts, model.pairings) { model.knownComputerEntries(hosts) }
    val connecting = model.directPairingHost?.takeUnless { model.directPairIsAutomatic }
    ComputersContent(
        hosts = entries.map { host ->
            val pairing = model.pairingFor(host.id)
            val state = effectiveHostConnection(host.id, connection, hostConnections, statuses)
            SettingsComputer(
                id = host.id,
                name = host.name,
                state = state,
                online = host.online && state == ConnectionState.Open && !host.hubCopy,
                lastSeen = host.lastSeen,
                activeThreads = remember(host.snapshot?.threads) {
                    host.snapshot?.threads?.count { it.placement == Placement.Active }
                },
                paired = pairing != null,
                directState = statuses[host.id]?.state,
                path = pairing?.iroh?.endpointId?.let { paths[it]?.kind },
                canConnectDirectly = model.canConnectDirectly(host),
                directError = model.directPairErrors[host.id],
            )
        },
        now = System.currentTimeMillis(),
        selected = model.orderingHost.ifEmpty { entries.firstOrNull()?.id.orEmpty() },
        connectingId = connecting,
        busy = connecting != null || model.pairingState is AppModel.PairingState.Pairing,
        onSelect = model::chooseOrderingHost,
        onAddComputer = onAddComputer,
        onConnect = { model.connectDirectly(it) },
        onForget = model::forget,
        onReconnect = if (!model.connects) null else {
            {
                model.reconnect()
                model.store.resync()
            }
        },
    )
}

@Composable
internal fun ComputersContent(
    hosts: List<SettingsComputer>,
    now: Long,
    selected: String,
    connectingId: String?,
    busy: Boolean,
    onSelect: (String) -> Unit,
    onAddComputer: () -> Unit,
    onConnect: (String) -> Unit,
    onForget: (String) -> Unit,
    onReconnect: (() -> Unit)?,
    initiallyForgetting: String? = null,
) {
    var forgettingId by rememberSaveable { mutableStateOf(initiallyForgetting) }
    val forgettingName = hosts.firstOrNull { it.id == forgettingId }?.name
    SettingsSection("Computers", "Threads shows the list from the selected computer.".takeIf { hosts.size > 1 }) {
        if (hosts.isEmpty()) {
            SettingsRow {
                Text("Open River Pilot on a paired computer to connect.", color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Column(Modifier.selectableGroup()) {
            hosts.forEachIndexed { index, host ->
                if (index > 0) SettingsDivider()
                val direct = host.paired
                val state = host.state
                val online = host.online
                val dotColor =
                    when {
                        online -> StatusColors.online
                        state == ConnectionState.Connecting -> RiverPilotPalette.subtle
                        else -> MaterialTheme.colorScheme.outline
                    }
                SettingsRow(Modifier.testTag("settings-computer-${host.id}").selectable(selected == host.id, role = Role.RadioButton, onClick = { onSelect(host.id) })) {
                    Spacer(Modifier.size(8.dp).background(dotColor, CircleShape))
                    Column(Modifier.weight(1f)) {
                        Text(host.name, style = MaterialTheme.typography.bodyLarge)
                        val detail =
                            when {
                                online -> {
                                    listOfNotNull(
                                        stringResource(R.string.settings_online),
                                        stringResource(settingsConnectionType(direct, host.directState, host.path)),
                                        host.activeThreads?.let { pluralStringResource(R.plurals.settings_thread_count, it, it) },
                                    ).joinToString(stringResource(R.string.conversation_detail_separator))
                                }
                                state == ConnectionState.Connecting -> stringResource(R.string.threads_connecting)
                                host.lastSeen > 0 -> stringResource(R.string.offline_last_seen, ThreadGrouping.timeAgo(host.lastSeen, now))
                                else -> stringResource(R.string.connection_offline)
                            }
                        Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (selected == host.id && hosts.size > 1) Icon(Icons.Filled.Check, null, Modifier.size(18.dp))
                    if (direct) {
                        TextButton(
                            onClick = { forgettingId = host.id },
                            modifier = Modifier.testTag("forget-computer-${host.id}"),
                        ) {
                            Text("Forget", color = MaterialTheme.colorScheme.error)
                        }
                    }
                }
                val connecting = connectingId == host.id
                val offerDirect = host.canConnectDirectly || connecting
                val directError = host.directError?.takeIf { !direct }
                if (offerDirect || directError != null) {
                    Column(Modifier.fillMaxWidth().padding(start = 34.dp, end = 16.dp, bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        if (offerDirect) {
                            Text("Pairs this phone directly with this computer so it works even when your desktop is off.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            TextButton(
                                onClick = { onConnect(host.id) },
                                enabled = !connecting && !busy,
                                contentPadding = PaddingValues(horizontal = 0.dp, vertical = 4.dp),
                                modifier = Modifier.testTag("connect-directly-${host.id}"),
                            ) {
                                if (connecting) {
                                    CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                                    Spacer(Modifier.size(8.dp))
                                    Text("Connecting…")
                                } else {
                                    Text("Connect directly")
                                }
                            }
                        }
                        directError?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error, modifier = Modifier.testTag("connect-directly-error-${host.id}")) }
                    }
                }
            }
        }
        if (hosts.isNotEmpty()) SettingsDivider()
        SettingsRow(Modifier.testTag("add-computer").clickable(role = Role.Button, onClick = onAddComputer)) {
            Text("Add a computer", Modifier.weight(1f))
            Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (onReconnect != null) {
            SettingsDivider()
            SettingsRow(
                Modifier.testTag("settings-reconnect").clickable(role = Role.Button, onClick = onReconnect),
            ) {
                Text(stringResource(if (hosts.size > 1) R.string.settings_reconnect_all else R.string.settings_reconnect), Modifier.weight(1f))
                Icon(Icons.Filled.Refresh, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
    if (forgettingId != null && forgettingName != null) {
        val targetId = forgettingId!!
        AlertDialog(
            onDismissRequest = { forgettingId = null },
            title = { Text("Forget $forgettingName?") },
            text = { Text("This phone unpairs from $forgettingName and must pair again to connect.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        forgettingId = null
                        onForget(targetId)
                    },
                    modifier = Modifier.testTag("forget-computer-confirm"),
                ) { Text("Forget", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { forgettingId = null }) { Text("Keep") } },
        )
    }
}

@Composable
private fun PalettePicker(current: PaletteChoice, pureBlack: Boolean, onSelect: (PaletteChoice) -> Unit) {
    val dark = MaterialTheme.colorScheme.surface.luminance() < 0.5f
    SettingsValue(stringResource(R.string.settings_theme), stringResource(current.label))
    LazyRow(
        Modifier.fillMaxWidth().selectableGroup().testTag("palette-picker"),
        state = rememberLazyListState(initialFirstVisibleItemIndex = current.ordinal),
        contentPadding = PaddingValues(start = 12.dp, end = 12.dp, bottom = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        items(PaletteChoice.entries) { choice ->
            val selected = choice == current
            val colors = remember(choice, dark, pureBlack) { choice.colors(dark, pureBlack) }
            val shape = RoundedCornerShape(12.dp)
            Column(
                Modifier.testTag("palette-${choice.name}")
                    .selectable(selected, role = Role.RadioButton, onClick = { onSelect(choice) })
                    .padding(4.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Column(
                    Modifier.background(colors.page, shape)
                        .border(if (selected) 2.dp else 1.dp, if (selected) colors.accent else colors.border, shape)
                        .padding(10.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Row(Modifier.size(76.dp, 18.dp), verticalAlignment = Alignment.CenterVertically) {
                        Spacer(Modifier.size(8.dp).background(colors.unread, CircleShape))
                        Spacer(Modifier.padding(start = 6.dp).size(36.dp, 5.dp).background(colors.muted, CircleShape))
                        if (selected) Icon(Icons.Filled.Check, null, Modifier.padding(start = 6.dp).size(18.dp), tint = colors.accent)
                    }
                    Box(Modifier.size(76.dp, 24.dp).background(colors.canvas, RoundedCornerShape(6.dp)).padding(5.dp)) {
                        Spacer(Modifier.align(Alignment.CenterEnd).size(46.dp, 14.dp).background(colors.selected, CircleShape))
                    }
                }
                Text(stringResource(choice.label), style = MaterialTheme.typography.labelMedium)
            }
        }
    }
}

@Composable
private fun ReadingSizePicker(current: Int, onSelect: (Int) -> Unit) {
    // Keep the slider still while dragging. Only its sample scales until the gesture finishes.
    val slider = rememberSliderState(
        value = current.toFloat(),
        trackRange = readingPercentRange.first.toFloat()..readingPercentRange.last.toFloat(),
        steps = readingPercentRange.count() - 2,
    )
    val preview = slider.value.roundToInt()
    val label = stringResource(R.string.settings_reading_size)
    val percent = stringResource(R.string.settings_reading_percent, preview)
    SettingsValue(label, percent)
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 12.dp)) {
        Slider(
            state = slider,
            onValueChange = { slider.value = it },
            onValueChangeFinished = { onSelect(slider.value.roundToInt()) },
            modifier = Modifier.testTag("reading-size").semantics {
                contentDescription = label
                stateDescription = percent
            },
        )
        val density = LocalDensity.current
        CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale * preview / current)) {
            Text(
                stringResource(R.string.settings_reading_sample),
                modifier = Modifier.testTag("reading-sample").fillMaxWidth()
                    .background(ConversationColors.page, RoundedCornerShape(12.dp)).padding(12.dp),
                style = MaterialTheme.typography.bodyMedium,
            )
        }
    }
}

private val Appearance.label: String get() = if (this == Appearance.System) "Automatic" else name

@Composable
private fun AppearancePicker(current: Appearance, onSelect: (Appearance) -> Unit, initiallyOpen: Boolean) {
    var open by remember { mutableStateOf(initiallyOpen) }
    SettingsRow(Modifier.clickable(role = Role.DropdownList, onClick = { open = true })) {
        Text("Appearance", Modifier.weight(1f))
        Text(current.label, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Box {
            Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                Appearance.entries.forEach { mode ->
                    DropdownMenuItem(
                        text = { Text(mode.label) },
                        modifier = Modifier.testTag("appearance-${mode.name}"),
                        trailingIcon = { if (mode == current) Icon(Icons.Filled.Check, "Selected", Modifier.size(18.dp)) },
                        onClick = { open = false; onSelect(mode) },
                    )
                }
            }
        }
    }
}
