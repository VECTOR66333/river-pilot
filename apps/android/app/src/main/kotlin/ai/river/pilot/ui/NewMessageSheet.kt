package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.SendReceipt
import ai.river.pilot.kit.NewThreadOptions
import ai.river.pilot.kit.NewThreadRequest
import ai.river.pilot.kit.RelayError
import ai.river.pilot.kit.ThreadGrouping
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadTriage
import ai.river.pilot.kit.cleanHostDisplayName
import ai.river.pilot.kit.mark
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.res.painterResource
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalBottomSheetProperties
import androidx.compose.material3.Surface
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NewMessageSheet(model: AppModel, initial: NewThreadOptions? = null, onDismiss: () -> Unit) {
    val store = model.store
    val hosts by store.hosts.collectAsStateWithLifecycle()
    val connection by store.connection.collectAsStateWithLifecycle()
    val preferredId = model.unifiedOrderingHost(hosts)
    val sortedHosts = remember(hosts, model.pairings) {
        val order = model.pairings.withIndex().associate { it.value.hostId to it.index }
        model.knownComputerEntries(hosts).sortedWith(compareBy({ order[it.id] ?: Int.MAX_VALUE }, { it.id }))
    }
    val suggested =
        sortedHosts.firstOrNull { !ThreadGrouping.isAllHosts(model.orderingHost) && it.id == model.orderingHost }
            ?: sortedHosts.firstOrNull { it.id == preferredId && it.online && it.snapshot?.capabilities?.newThreads == true }
            ?: sortedHosts.firstOrNull { it.online && it.snapshot?.capabilities?.newThreads == true }
            ?: sortedHosts.firstOrNull { it.id == preferredId && it.online }
            ?: sortedHosts.firstOrNull { it.online }
            ?: sortedHosts.firstOrNull()
    val choices = remember(hosts, model.orderingHost, preferredId) {
        ThreadTriage.fleet(hosts, orderingHost = model.orderingHost, preferredOrderingHost = preferredId)
    }
    var recipientHost by rememberSaveable { mutableStateOf<String?>(null) }
    var recipientId by rememberSaveable { mutableStateOf<String?>(null) }
    var warpMenu by remember { mutableStateOf(false) }
    var starting by remember { mutableStateOf(false) }
    var failed by rememberSaveable { mutableStateOf(false) }
    val recipient = choices.firstOrNull { it.hostId == recipientHost && it.thread.id == recipientId }
    val draftState = rememberMessageDraft(model, thread = null, recipient = recipient?.key)
    val draft = draftState.text
    // Only a pristine draft follows the sidebar. Never substitute a different computer when a
    // saved one is missing, or drop a dissolved warp from an unconfirmed request.
    val options = draftState.creation ?: initial ?: suggested?.let { NewThreadOptions(it.id) }
    val hostId = options?.host
    val host = sortedHosts.firstOrNull { it.id == hostId }
    val warpId = options?.warp
    val warps = host?.warps.orEmpty()
    val warp = warps.firstOrNull { it.id == warpId }
    val queues = hostId != null && store.threadStarts.queues(hostId)
    val online = host?.hasCurrentSnapshot == true && connection == ConnectionState.Open
    val canStart = host?.snapshot?.capabilities?.newThreads == true && (online || queues)
    val attached = draftState.attachments
    val canAttach = recipientId == null && canStart && online && host?.snapshot?.capabilities?.attachments == true
    val attacher = if (draftState.ready && hostId != null) {
        rememberAttacher(
            store, hostId, enabled = canAttach,
            room = NewThreadRequest.ATTACHMENT_LIMIT - attached.size,
        ) { file ->
            if (draftState.creation?.host == hostId) draftState.attachments = draftState.attachments + file
        }
    } else null
    val locked = starting || !draftState.ready || attacher?.busy == true
    val ready = if (recipientId == null) canStart && (warpId == null || warp != null || draftState.attempted)
        else recipient != null && attached.isEmpty() && (recipient.hostOnline && connection == ConnectionState.Open || store.queuesSends(recipient.key))
    val sendable = ready && !locked && draftState.canSubmit && (draft.isNotBlank() || attached.isNotEmpty())
    val pending by store.threadStarts.queued.collectAsStateWithLifecycle()
    val restored = draftState.restoredRequestId
    LaunchedEffect(restored, pending) {
        // A process can die after the outbox commits but before the editor is cleared.
        if (restored != null && draftState.attempted && options != null && pending.isNotEmpty()) {
            val id = options.request(restored, draft, attached).id
            if (pending.any { it.start.id == id }) draftState.confirmed(restored)
        }
    }
    val busy by store.threadStarts.busy.collectAsStateWithLifecycle()
    val storageProblem by store.threadStarts.storageProblem.collectAsStateWithLifecycle()
    var optionsRefused by remember { mutableStateOf(false) }
    fun choose(next: NewThreadOptions) {
        draftState.creation = next
        failed = false
        optionsRefused = false
    }
    val scope = rememberCoroutineScope()
    val editor = remember { FocusRequester() }

    // Only Cancel discards the draft. Back, a swipe down and a tap outside close the sheet and
    // keep it, saved for the next time the sheet opens.
    fun cancel() {
        draftState.discard()
        onDismiss()
    }

    fun open(key: ThreadKey) {
        onDismiss()
        model.open(key)
    }

    fun submit() {
        val text = draft.trim()
        if (starting || !sendable) return
        if (recipient != null) {
            starting = true
            failed = false
            val finish = draftState.submit()
            store.send(recipient.hostId, recipient.thread.id, text, draftState.requestId, delivery = recipient.thread.sendDelivery) { receipt ->
                val accepted = receipt != SendReceipt.StorageUnavailable
                val retained = finish(accepted)
                starting = false
                if (scope.isActive) {
                    if (accepted) open(recipient.key) else failed = true
                }
                retained
            }
            return
        }
        if (options == null || recipientId != null) return
        starting = true
        failed = false
        optionsRefused = false
        scope.launch {
            try {
                val key = draftState.startThread(options, store.threadStarts::submit)
                if (key == null) onDismiss() else open(key)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                optionsRefused = failure is RelayError.HostError && options.request(draftState.requestId, draft, attached).hasOptions
                failed = true
            } finally {
                starting = false
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = { if (!starting) onDismiss() },
        sheetState = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded)),
        sheetGesturesEnabled = !starting,
        properties = ModalBottomSheetProperties(shouldDismissOnBackPress = !starting, shouldDismissOnClickOutside = !starting),
    ) {
        BoxWithConstraints(Modifier.fillMaxWidth().imePadding()) {
            val editorLimit = (maxHeight * 0.5f).coerceAtLeast(RiverPilotMetrics.touchTarget)
            Column(Modifier.fillMaxWidth()) {
                CenterAlignedTopAppBar(
                    expandedHeight = RiverPilotMetrics.topBarHeight,
                    windowInsets = WindowInsets(0),
                    title = {
                        Text(stringResource(R.string.dock_new_message), Modifier.semantics { heading() },
                            style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    },
                    navigationIcon = { TextButton(onClick = ::cancel, enabled = !starting) { Text(stringResource(R.string.common_cancel)) } },
                )
                val dismissOnScroll = rememberDismissKeyboardOnScroll()
                LazyColumn(
                    modifier = Modifier.fillMaxWidth().weight(1f, fill = false).nestedScroll(dismissOnScroll),
                    contentPadding = PaddingValues(start = RiverPilotMetrics.pageMargin, end = RiverPilotMetrics.pageMargin, bottom = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    item {
                        Row(
                            Modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.touchTarget), horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(stringResource(R.string.conversation_recipient), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            if (recipientId != null) {
                                Surface(
                                    onClick = { recipientHost = null; recipientId = null; failed = false },
                                    enabled = !starting,
                                    shape = CircleShape,
                                    color = MaterialTheme.colorScheme.surfaceContainerHigh,
                                    modifier = Modifier.weight(1f, fill = false).testTag("clear-recipient"),
                                ) {
                                    Row(
                                        Modifier.padding(start = 12.dp, end = 8.dp, top = 6.dp, bottom = 6.dp),
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Text(
                                            recipient?.thread?.title?.ifBlank { stringResource(R.string.search_untitled) } ?: stringResource(R.string.conversation_unavailable),
                                            Modifier.weight(1f, fill = false),
                                            style = MaterialTheme.typography.titleSmall,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        Icon(Icons.Filled.Close, stringResource(R.string.conversation_change_recipient), Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                            } else {
                                Column(Modifier.weight(1f)) {
                                    Text(
                                        stringResource(if (canStart) R.string.conversation_new_thread else R.string.conversation_choose_thread),
                                        style = MaterialTheme.typography.titleSmall, maxLines = 2, overflow = TextOverflow.Ellipsis,
                                    )
                                    ComputerChoice(sortedHosts, options, draftState.attempted, enabled = !locked && attached.isEmpty()) { id ->
                                        choose(NewThreadOptions(id))
                                    }
                                }
                            }
                        }
                    }
                    if (recipientId == null && canStart && options != null && (warps.isNotEmpty() || warpId != null)) item {
                        Row(
                            Modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.touchTarget),
                            horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(stringResource(R.string.conversation_destination), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Box {
                                TextButton(enabled = !locked, onClick = { warpMenu = true }) {
                                    warp?.color?.let { color ->
                                        Spacer(Modifier.padding(end = 6.dp).size(8.dp).background(StatusColors.warp(color), CircleShape))
                                    }
                                    Text(
                                        warp?.name ?: stringResource(if (warpId == null) R.string.conversation_no_warp else R.string.conversation_warp_unavailable),
                                        Modifier.weight(1f, fill = false), maxLines = 2, overflow = TextOverflow.Ellipsis,
                                    )
                                    Icon(Icons.Filled.ArrowDropDown, contentDescription = stringResource(R.string.conversation_choose_warp), modifier = Modifier.size(18.dp))
                                }
                                DropdownMenu(expanded = warpMenu, onDismissRequest = { warpMenu = false }) {
                                    DropdownMenuItem(text = { Text(stringResource(R.string.conversation_no_warp)) }, onClick = { choose(options.copy(warp = null)); warpMenu = false })
                                    for (choice in warps) {
                                        DropdownMenuItem(
                                            leadingIcon = { Spacer(Modifier.size(8.dp).background(StatusColors.warp(choice.color), CircleShape)) },
                                            text = { Text(choice.name) },
                                            onClick = { choose(options.copy(warp = choice.id)); warpMenu = false },
                                        )
                                    }
                                }
                            }
                        }
                    }
                    if (recipientId == null && options != null && host != null && canStart) item {
                        CreationChoices(model, host, options, enabled = !locked, online = online, onChoose = ::choose)
                        if (canAttach && attacher != null) {
                            TextButton(
                                onClick = { choose(options); attacher.attach() },
                                enabled = !locked && attached.size < NewThreadRequest.ATTACHMENT_LIMIT,
                                modifier = Modifier.testTag("new-thread-attach"),
                            ) { Text(stringResource(R.string.conversation_attach_files)) }
                        }
                    }
                    if (storageProblem) item {
                        Text("Couldn’t update saved thread starts. An unsaved discard may return on restart.")
                        TextButton(onClick = { store.threadStarts.retryStorage() }) { Text(stringResource(R.string.inbox_retry)) }
                    }
                    if (pending.isNotEmpty()) item { Text("Waiting to start", style = MaterialTheme.typography.titleSmall) }
                    items(pending, key = { "start-${it.start.id}" }) { entry ->
                        val name = cleanHostDisplayName(sortedHosts.firstOrNull { it.id == entry.start.host }?.name)
                        QueuedStart(entry, name ?: entry.start.host, entry.start.id in busy, store.threadStarts)
                    }
                    item {
                        Text(
                            stringResource(if (recipientId == null && !canStart) R.string.conversation_choose_recipient else R.string.conversation_alternative_recipient), Modifier.padding(top = 12.dp, bottom = 6.dp),
                            style = MaterialTheme.typography.labelMedium,
                        )
                    }
                    if (choices.isEmpty()) item { Text(stringResource(R.string.conversation_no_threads), style = MaterialTheme.typography.bodyMedium) }
                    items(choices, key = { it.id }) { row ->
                        val selected = row.hostId == recipientHost && row.thread.id == recipientId
                        Surface(
                            onClick = {
                                recipientHost = row.hostId
                                recipientId = row.thread.id
                                failed = false
                                editor.requestFocus()
                            },
                            enabled = !locked && attached.isEmpty() && !draftState.attempted, shape = MaterialTheme.shapes.small,
                            color = MaterialTheme.colorScheme.surfaceContainer,
                        ) {
                            Row(
                                Modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.touchTarget).padding(horizontal = 12.dp, vertical = 8.dp),
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Column(
                                    Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(2.dp, Alignment.CenterVertically),
                                ) {
                                    Text(row.thread.title.ifBlank { stringResource(R.string.search_untitled) }, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    Text(
                                        listOfNotNull(row.warpName, row.mark.localizedLabel(), row.hostName.takeIf { hosts.size > 1 }).joinToString(stringResource(R.string.conversation_detail_separator)),
                                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        maxLines = 2, overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                if (selected) Icon(Icons.Filled.Check, contentDescription = null, modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                }
                Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp)) {
                    if (recipientId == null) {
                        AttachmentsRow(attached, onRemove = { if (!locked) draftState.attachments = attached - it })
                        val status = when {
                            attacher?.busy == true -> stringResource(R.string.conversation_attaching)
                            attacher?.error != null -> attacher.error
                            options != null && !canStart && draftState.creation != null -> "This computer is unavailable."
                            queues && canStart -> "Offline. This thread will start when this computer reconnects."
                            draftState.attempted && !failed && !starting -> stringResource(R.string.conversation_start_unconfirmed)
                            else -> null
                        }
                        if (status != null) Text(status, style = MaterialTheme.typography.bodySmall)
                    }
                    RiverPilotTextField(
                        value = draft, onValueChange = {
                            if (recipientId == null && draftState.creation == null && options != null && canStart) choose(options)
                            draftState.text = it
                            failed = false
                        }, enabled = !starting && draftState.ready,
                        placeholder = stringResource(
                            when {
                                recipientId != null -> R.string.common_message
                                canStart -> R.string.conversation_new_thread_prompt
                                else -> R.string.conversation_choose_thread_prompt
                            },
                        ),
                        modifier = Modifier.fillMaxWidth().heightIn(max = editorLimit).focusRequester(editor).testTag("new-message-text"),
                        maxLines = 8,
                        trailingIcon = {
                            val label = stringResource(when {
                                starting -> R.string.conversation_starting
                                failed || draftState.attempted -> R.string.inbox_retry
                                queues && recipientId == null -> R.string.conversation_waiting_to_send
                                else -> R.string.common_send
                            })
                            FilledIconButton(
                                onClick = ::submit, enabled = sendable,
                                modifier = Modifier.size(RiverPilotMetrics.touchTarget).testTag("new-message-send").semantics { contentDescription = label },
                            ) {
                                if (starting) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                                else Icon(painterResource(R.drawable.ic_thread_arrow_up), contentDescription = null, modifier = Modifier.size(20.dp))
                            }
                        },
                    )
                    MessageDraftProblem(draftState)
                    if (failed) Text(
                        if (optionsRefused && recipientId == null) "The computer refused these options. Check them or update River Pilot there."
                        else stringResource(if (recipientId == null) R.string.conversation_start_unconfirmed else R.string.send_storage_failed),
                        Modifier.padding(start = 12.dp, top = 4.dp), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error,
                    )
                }
            }
        }
    }
}
