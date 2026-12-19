package ai.river.pilot.lab

import ai.river.pilot.Appearance
import ai.river.pilot.DraftRecord
import ai.river.pilot.kit.Attachment
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.ui.AdvancedSettingsContent
import ai.river.pilot.ui.ComputersContent
import ai.river.pilot.ui.DraftRecoveryContent
import ai.river.pilot.ui.PilotSheet
import ai.river.pilot.ui.RecoveredDraftContent
import ai.river.pilot.ui.RiverPilotTheme
import ai.river.pilot.ui.SavedConversationsContent
import ai.river.pilot.ui.SettingsComputer
import ai.river.pilot.ui.SettingsFormContent
import ai.river.pilot.ui.SettingsScaffold
import ai.river.pilot.ui.ThirdPartyLicensesContent
import ai.river.pilot.ui.ThirdPartyNotices
import ai.river.pilot.ui.ThreadNotificationControls
import ai.river.pilot.ui.UpdatesUnavailableRow
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.movableContentOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp

private const val now = 1_750_000_000_000L
private val unavailable = ConnectionState.Offline("Computer unavailable")
private val sampleComputers =
    listOf(
        "studio" to "Studio Mac",
        "mini" to "Mac mini",
        "laptop" to "Laptop",
        "build" to "Build Mac",
        "test" to "Test Mac",
    )

@Composable
internal fun SettingsScene(id: String) {
    val open = LocalOpenScene.current
    val longText = LocalLongText.current
    var advanced by remember { mutableStateOf(id in setOf("storage", "clear-cache", "advanced")) }
    var licenses by remember { mutableStateOf(id == "licenses") }
    var initialOverlay by remember { mutableStateOf<String?>(id) }
    var offline by remember {
        mutableStateOf(id in setOf("settings-offline", "storage", "clear-cache"))
    }
    var cache by remember { mutableLongStateOf(if (offline) 31_426L else 0L) }
    var selected by remember { mutableStateOf("studio") }
    var appearance by remember { mutableStateOf(Appearance.System) }
    val labPalette = LocalLabPalette.current
    val labBlack = LocalPureBlack.current
    val labReading = LocalReadingPercent.current
    var palette by remember(labPalette) { mutableStateOf(labPalette) }
    var black by remember(labBlack) { mutableStateOf(labBlack) }
    var reading by remember(labReading) { mutableIntStateOf(labReading) }
    var pill by remember { mutableStateOf(true) }
    var fold by remember { mutableStateOf(true) }
    var alerts by remember { mutableStateOf(id == "notifications" || id == "notifications-needs") }
    var allowed by remember { mutableStateOf(alerts) }
    var needs by remember { mutableStateOf(true) }
    var replies by remember { mutableStateOf(id != "notifications-needs") }
    var recovered by remember { mutableStateOf(id == "draft-recovery" || id == "recovered-text") }
    val density = LocalDensity.current
    val scroll =
        rememberScrollState(
            when {
                id == "settings-more" -> Int.MAX_VALUE
                id == "appearance" && density.fontScale >= 1.5f ->
                    with(density) { 320.dp.roundToPx() }
                else -> 0
            }
        )
    val hosts =
        remember(id, longText, offline) {
            val count =
                when (id) {
                    "settings-many",
                    "settings-more" -> 5
                    "computers" -> 2
                    else -> 1
                }
            sampleComputers.take(count).map { (key, name) ->
                SettingsComputer(
                    id = key,
                    name =
                        if (longText) "$name — Entwicklungsumgebung für die Umgebungsvorschau"
                        else name,
                    state = if (offline) unavailable else ConnectionState.Open,
                    online = !offline,
                    lastSeen = now - 180_000,
                    activeThreads = 7,
                    paired = key == "studio",
                )
            }
        }
    ThreadsScene("threads")
    val content: @Composable () -> Unit = {
        PilotSheet(onDismiss = { open("threads") }, dismissOnBack = false) {
            BackHandler { open("threads") }
            if (licenses) {
                BackHandler { licenses = false }
                ThirdPartyLicensesContent(ThirdPartyNotices.State.Missing) { licenses = false }
            } else {
                SettingsScaffold(
                    advanced = advanced,
                    onBack = {
                        advanced = false
                        initialOverlay = null
                    },
                    onDone = { open("threads") },
                ) { modifier ->
                    if (advanced) {
                        Diagnostics(
                            modifier,
                            hosts.first(),
                            cache,
                            confirming = initialOverlay == "clear-cache",
                            onClear = { cache = 0L },
                            onReconnect = { offline = false },
                        )
                    } else {
                        SettingsFormContent(
                            modifier = modifier,
                            scroll = scroll,
                            onAdvanced = {
                                advanced = true
                                initialOverlay = null
                            },
                            onLicenses = {
                                licenses = true
                                initialOverlay = null
                            },
                            notice = null,
                            waiting = 0,
                            drafts = {
                                if (recovered) {
                                    RecoveredDraft(
                                        hosts.first(),
                                        initialOverlay == "recovered-text",
                                    ) {
                                        recovered = false
                                    }
                                }
                            },
                            computers = {
                                ComputersContent(
                                    hosts = hosts,
                                    now = now,
                                    selected = selected,
                                    connectingId = null,
                                    busy = false,
                                    onSelect = { selected = it },
                                    onAddComputer = { open("add-computer") },
                                    onConnect = { open("pair-confirm") },
                                    onForget = { open("welcome") },
                                    onReconnect = { offline = false },
                                    initiallyForgetting =
                                        "studio".takeIf { initialOverlay == "forget-computer" },
                                )
                            },
                            alerts = {
                                ThreadNotificationControls(
                                    allowed = allowed,
                                    enabled = alerts,
                                    needsYou = needs,
                                    replies = replies,
                                    onEnable = {
                                        alerts = it
                                        if (it) allowed = true
                                    },
                                    onNeedsYou = { needs = it },
                                    onReplies = { replies = it },
                                    onSettings = { allowed = true },
                                )
                            },
                            updates = { UpdatesUnavailableRow() },
                            appearance = appearance,
                            onAppearance = { appearance = it },
                            pureBlack = black,
                            onPureBlack = { black = it },
                            palette = palette,
                            onPalette = { palette = it },
                            readingPercent = reading,
                            onReadingPercent = { reading = it },
                            showRequestPill = pill,
                            onRequestPill = { pill = it },
                            foldIdleThreads = fold,
                            onFoldIdleThreads = { fold = it },
                            appearanceInitiallyOpen = initialOverlay == "appearance",
                        )
                    }
                }
            }
        }
    }
    val labDark = MaterialTheme.colorScheme.surface.luminance() < 0.5f
    val dark = if (appearance == Appearance.System) labDark else appearance == Appearance.Dark
    // Keep dialog and menu state when a local choice first overrides the surrounding Lab theme.
    val form = remember { movableContentOf<@Composable () -> Unit> { it() } }
    CompositionLocalProvider(
        LocalDensity provides Density(density.density, density.fontScale * reading / labReading)
    ) {
        if (dark == labDark && palette == labPalette && black == labBlack) form(content)
        else RiverPilotTheme(dark, palette, black) { form(content) }
    }
}

@Composable
private fun Diagnostics(
    modifier: Modifier,
    host: SettingsComputer,
    cache: Long,
    confirming: Boolean,
    onClear: () -> Unit,
    onReconnect: () -> Unit,
) {
    val pairing =
        remember(host) {
            DirectPairing(
                "wss://127.0.0.1/client",
                ByteArray(32),
                host.id,
                host.name,
                "sample-phone",
            )
        }
    AdvancedSettingsContent(
        modifier = modifier,
        pairedList = listOf(pairing),
        connection = host.state,
        lastFailure = null,
        pairingStatuses = emptyMap(),
        irohPaths = emptyMap(),
        endpointDiagnostics = { null },
        diagnostics = emptyList(),
        now = now,
        onCopy = {},
        onReconnect = onReconnect,
        storage = {
            SavedConversationsContent(
                cache,
                waiting = 0,
                clearing = false,
                failed = false,
                onClear,
                confirming,
            )
        },
    )
}

@Composable
private fun RecoveredDraft(host: SettingsComputer, showText: Boolean, onDiscard: () -> Unit) {
    val row =
        remember(host.id) { DraftRecord("saved-review", ThreadKey(host.id, "review"), null, true) }
    DraftRecoveryContent(
        rows = listOf(row),
        hosts = listOf(HostState(host.id, host.name, host.online, host.lastSeen)),
        thread = null,
        visible = null,
        failed = false,
        onRetry = {},
        initialSelection = row.filename.takeIf { showText },
    ) { record, close ->
        RecoveredDraftContent(
            record = record,
            text = "Keep the final comparison for review.",
            attachments =
                listOf(
                    Attachment("/attachments/review.pdf", "Review notes.pdf", "application/pdf")
                ),
            pictures = null,
            ready = true,
            loading = false,
            canCopy = true,
            canDiscard = true,
            onCopy = {},
            onDiscard = {
                onDiscard()
                true
            },
            close = close,
            problem = {},
        )
    }
}
