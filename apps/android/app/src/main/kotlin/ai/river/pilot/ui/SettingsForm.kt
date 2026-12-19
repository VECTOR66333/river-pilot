package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.Appearance
import ai.river.pilot.BuildConfig
import ai.river.pilot.PaletteChoice
import ai.river.pilot.R
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.PairingConnectionStatus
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
    val hosts by model.store.hosts.collectAsStateWithLifecycle()
    val pairingStatuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val entries =
        remember(hosts, model.pairings) {
            val byId = hosts.associateBy { it.id }
            val extraPaired =
                model.pairings
                    .filter { it.hostId !in byId }
                    .map { HostState(it.hostId, it.hostName, online = false, lastSeen = 0L) }
            (hosts + extraPaired).sortedBy { it.id }
        }
    Column(
        modifier.fillMaxSize().verticalScroll(scroll).padding(horizontal = RiverPilotMetrics.pageMargin, vertical = 16.dp),
        verticalArrangement = Arrangement.spacedBy(24.dp),
    ) {
        DraftRecovery(model)
        model.notice?.let { notice ->
            SettingsSection {
                SettingsRow {
                    Text(notice, color = StatusColors.waiting, style = MaterialTheme.typography.bodyMedium)
                }
            }
        }
        ComputersSection(
            model = model,
            hosts = entries,
            statuses = pairingStatuses,
            selected = model.orderingHost.ifEmpty { entries.firstOrNull()?.id.orEmpty() },
            onSelect = model::chooseOrderingHost,
            onAddComputer = onAddComputer,
        )
        SettingsSection {
            SettingsRow(Modifier.clickable(role = Role.Button, onClick = onAdvanced)) {
                Text("Advanced", Modifier.weight(1f))
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        SettingsSection("Appearance") {
            AppearancePicker(model.appearance, model::chooseAppearance)
            SettingsDivider()
            SettingsRow(
                Modifier.testTag("pure-black").toggleable(
                    value = model.pureBlack,
                    role = Role.Switch,
                    onValueChange = model::choosePureBlack,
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
                Switch(checked = model.pureBlack, onCheckedChange = null)
            }
            SettingsDivider()
            PalettePicker(model.palette, model.pureBlack, model::choosePalette)
            SettingsDivider()
            ReadingSizePicker(model.readingPercent, model::chooseReadingPercent)
            SettingsDivider()
            SettingsRow(
                Modifier.testTag("fold-idle-threads")
                    .toggleable(
                        value = model.foldIdleThreads,
                        role = Role.Switch,
                        onValueChange = model::chooseFoldIdleThreads,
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
                Switch(checked = model.foldIdleThreads, onCheckedChange = null)
            }
        }
        SettingsSection {
            SettingsValue("Version", BuildConfig.VERSION_NAME)
            SettingsDivider()
            UpdatesSettingsRows(model.updates)
            SettingsDivider()
            SettingsRow(Modifier.testTag("third-party-licenses").clickable(role = Role.Button, onClick = onLicenses)) {
                Text("Third-party licenses", Modifier.weight(1f))
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        ThreadNotificationSettings(model)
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

@Composable
private fun ComputersSection(
    model: AppModel,
    hosts: List<HostState>,
    statuses: Map<String, PairingConnectionStatus>,
    selected: String,
    onSelect: (String) -> Unit,
    onAddComputer: () -> Unit,
) {
    var forgettingId by rememberSaveable { mutableStateOf<String?>(null) }
    val forgettingName = hosts.firstOrNull { it.id == forgettingId }?.name ?: forgettingId?.let { model.pairingFor(it)?.hostName }
    SettingsSection("Computers", "Threads shows the list from the selected computer.".takeIf { hosts.size > 1 }) {
        if (hosts.isEmpty()) {
            SettingsRow {
                Text("Open River Pilot on a paired computer to connect.", color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Column(Modifier.selectableGroup()) {
            hosts.forEachIndexed { index, host ->
                if (index > 0) SettingsDivider()
                val direct = model.isDirectlyPaired(host.id)
                val status = statuses[host.id]
                val dotColor =
                    when {
                        host.online -> StatusColors.online
                        direct && status?.state == ConnectionState.Connecting -> RiverPilotPalette.subtle
                        else -> MaterialTheme.colorScheme.outline
                    }
                SettingsRow(Modifier.selectable(selected == host.id, role = Role.RadioButton, onClick = { onSelect(host.id) })) {
                    Spacer(Modifier.size(8.dp).background(dotColor, CircleShape))
                    Column(Modifier.weight(1f)) {
                        Text(host.name, style = MaterialTheme.typography.bodyLarge)
                        val count = remember(host.snapshot?.threads) { host.snapshot?.threads?.count { it.placement == Placement.Active } }
                        val detail =
                            when {
                                host.online && count == null -> "Online"
                                host.online && count == 1 -> "Online · 1 thread"
                                host.online -> "Online · $count threads"
                                direct && status?.state == ConnectionState.Connecting -> "Connecting…"
                                host.lastSeen > 0 -> "Last seen ${ThreadGrouping.timeAgo(host.lastSeen, System.currentTimeMillis())}"
                                else -> "Offline"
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
                val connecting = model.directPairingHost == host.id && !model.directPairIsAutomatic
                val offerDirect = model.canConnectDirectly(host) || connecting
                val directError = model.directPairErrors[host.id]?.takeIf { !direct }
                if (offerDirect || directError != null) {
                    Column(Modifier.fillMaxWidth().padding(start = 34.dp, end = 16.dp, bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        if (offerDirect) {
                            Text("Pairs this phone directly with this computer so it works even when your desktop is off.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            val busy = (model.directPairingHost != null && !model.directPairIsAutomatic) || model.pairingState is AppModel.PairingState.Pairing
                            TextButton(
                                onClick = { model.connectDirectly(host.id) },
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
                        model.forget(targetId)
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
private fun AppearancePicker(current: Appearance, onSelect: (Appearance) -> Unit) {
    var open by remember { mutableStateOf(false) }
    SettingsRow(Modifier.clickable(role = Role.DropdownList, onClick = { open = true })) {
        Text("Appearance", Modifier.weight(1f))
        Text(current.label, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Box {
            Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                Appearance.entries.forEach { mode ->
                    DropdownMenuItem(
                        text = { Text(mode.label) },
                        trailingIcon = { if (mode == current) Icon(Icons.Filled.Check, "Selected", Modifier.size(18.dp)) },
                        onClick = { open = false; onSelect(mode) },
                    )
                }
            }
        }
    }
}
