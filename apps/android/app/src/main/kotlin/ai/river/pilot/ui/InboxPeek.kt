package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadStore
import ai.river.pilot.kit.TranscriptEntry
import ai.river.pilot.kit.TranscriptState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle

/** Called once per thread, even when a focused cut approval and its preview share a transcript. */
@Composable
internal fun RetainInboxTranscript(store: ThreadStore, thread: ThreadKey) {
    val host by
        remember(store, thread.host) { store.observeHost(thread.host) }
            .collectAsStateWithLifecycle(store.host(thread.host))
    DisposableEffect(store, thread) {
        store.ensureTranscript(thread)
        onDispose { store.releaseTranscript(thread) }
    }
    LaunchedEffect(host?.syncGeneration) {
        if (host?.hasCurrentSnapshot == true) store.ensureTranscript(thread)
    }
}

/** A preview never opens the thread, acknowledges unread messages or presents live controls. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun InboxPeek(
    model: AppModel,
    key: ThreadKey,
    snapshotQuestion: Item? = null,
    onClose: () -> Unit,
) {
    val store = model.store
    val host by
        remember(store, key) { store.observeHost(key.host) }
            .collectAsStateWithLifecycle(store.host(key.host))
    val transcript by
        remember(store, key) { store.observeTranscript(key) }
            .collectAsStateWithLifecycle(store.transcript(key))
    InboxPeekContent(
        host,
        key,
        transcript,
        snapshotQuestion,
        onRetry = { store.ensureTranscript(key) },
        onClose = onClose,
        onOpen = { model.open(key) },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun InboxPeekContent(
    host: HostState?,
    key: ThreadKey,
    transcript: TranscriptState,
    snapshotQuestion: Item? = null,
    onRetry: () -> Unit,
    onClose: () -> Unit,
    onOpen: () -> Unit,
) {
    val thread = host?.thread(key.thread)
    // Resolution can arrive in the transcript before the snapshot. Check even items folded into
    // work.
    val pendingQuestion =
        remember(snapshotQuestion, transcript) {
            snapshotQuestion?.takeUnless { question ->
                transcript.items.any { it.id == question.id && !it.isPendingRequest }
            }
        }
    val tail = remember(transcript) { transcript.entries.takeLast(24).asReversed() }
    val history =
        remember(tail, pendingQuestion?.id) {
            if (pendingQuestion == null) tail
            else
                tail.filterNot { it is TranscriptEntry.Message && it.item.id == pendingQuestion.id }
        }
    ModalBottomSheet(
        onDismissRequest = onClose,
        containerColor = RiverPilotPalette.page,
        sheetState =
            rememberBottomSheetState(
                SheetValue.Hidden,
                setOf(SheetValue.Hidden, SheetValue.Expanded),
            ),
    ) {
        Column(Modifier.fillMaxWidth().padding(pagePadding).testTag("thread-peek")) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    thread?.title ?: stringResource(R.string.conversation_title),
                    Modifier.weight(1f).semantics { heading() },
                    style = MaterialTheme.typography.titleMedium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                IconButton(onClick = onClose, modifier = Modifier.testTag("peek-close")) {
                    Icon(Icons.Filled.Close, stringResource(R.string.review_close_peek))
                }
            }
            LazyColumn(
                Modifier.fillMaxWidth().weight(1f, fill = false).testTag("peek-transcript"),
                reverseLayout = true,
                verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.Bottom),
            ) {
                // The snapshot can have a pending question outside the loaded transcript page.
                if (pendingQuestion != null)
                    item {
                        Column(
                            Modifier.fillMaxWidth()
                                .background(RiverPilotPalette.card, RoundedCornerShape(14.dp))
                                .padding(12.dp)
                                .testTag("peek-pending-question"),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Caption(
                                stringResource(R.string.review_pending_question),
                                Modifier.semantics { heading() },
                            )
                            PeekText(pendingQuestion)
                        }
                    }
                if (transcript.error != null)
                    item {
                        Column {
                            Caption(stringResource(R.string.review_failed_peek))
                            TextButton(
                                onClick = onRetry,
                                modifier = Modifier.testTag("peek-retry"),
                            ) {
                                Text(stringResource(R.string.inbox_retry))
                            }
                        }
                    }
                else if (tail.isEmpty() && pendingQuestion == null)
                    item {
                        Caption(
                            stringResource(
                                when {
                                    transcript.loaded -> R.string.review_empty_peek
                                    thread == null || host?.online != true ->
                                        R.string.review_no_copy
                                    else -> R.string.review_loading_peek
                                }
                            )
                        )
                    }
                items(history, key = { it.id }) { entry ->
                    when (entry) {
                        is TranscriptEntry.Work -> Caption(stringResource(R.string.review_work))
                        is TranscriptEntry.Message -> {
                            val item = entry.item
                            val label =
                                when (item.kind) {
                                    ItemKind.Question -> R.string.needs_kind_question
                                    ItemKind.Approval -> R.string.needs_kind_approval
                                    ItemKind.User ->
                                        if (item.from == null) R.string.review_user
                                        else R.string.review_peer
                                    ItemKind.Assistant -> R.string.review_assistant
                                    ItemKind.Peer -> R.string.review_peer
                                    else -> R.string.review_work
                                }
                            Column(Modifier.fillMaxWidth()) {
                                Caption(stringResource(label))
                                PeekText(item)
                            }
                        }
                    }
                }
                if (tail.size < transcript.entries.size || transcript.before != null)
                    item { Caption(stringResource(R.string.review_earlier)) }
            }
            Button(
                onClick = {
                    onClose()
                    onOpen()
                },
                modifier = Modifier.fillMaxWidth().testTag("peek-open-thread"),
            ) {
                Text(stringResource(R.string.needs_open_thread))
            }
        }
    }
}

@Composable
private fun PeekText(item: Item) {
    val text =
        if (item.kind == ItemKind.Question)
            item.request?.questions?.firstOrNull()?.question ?: item.shownText
        else item.shownText
    SelectionContainer {
        val preview = text.take(2048)
        if (item.kind == ItemKind.Approval) {
            // Never interpret a command as Markdown.
            Text(
                preview,
                maxLines = 12,
                overflow = TextOverflow.Ellipsis,
                style = MaterialTheme.typography.bodyMedium,
                fontFamily = FontFamily.Monospace,
            )
        } else {
            MarkdownView(preview)
        }
    }
    if (text.length > 2048) Caption(stringResource(R.string.peek_more))
}
