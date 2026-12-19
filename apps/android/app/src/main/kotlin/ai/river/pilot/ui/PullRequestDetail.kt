package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.CheckLog
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.MergeMethod
import ai.river.pilot.kit.MergeOutcome
import ai.river.pilot.kit.PullRequestCheck
import ai.river.pilot.kit.PullRequestTarget
import ai.river.pilot.kit.badges
import ai.river.pilot.kit.githubPullRequest
import ai.river.pilot.kit.mergeObstacle
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.os.Build
import android.os.PersistableBundle
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** Held above the lists: the result remains visible even when a merge removes the row. */
@Composable
internal fun PullRequestDetail(model: AppModel, opened: HostedPR, dismiss: () -> Unit) {
    val store = model.store
    val board = model.dashboard
    val hosts by store.hosts.collectAsStateWithLifecycle()
    val connection by store.connection.collectAsStateWithLifecycle()
    val connections by store.hostConnections.collectAsStateWithLifecycle()
    val pairings by model.pairingStatuses.collectAsStateWithLifecycle()
    val snapshots by board.snapshots.collectAsStateWithLifecycle()
    val generations by board.currentGenerations.collectAsStateWithLifecycle()
    val attempts by board.merges.collectAsStateWithLifecycle()
    val current =
        remember(hosts, snapshots, opened) {
            board.pullRequests(store).firstOrNull {
                it.id == opened.id &&
                    it.hostId == opened.hostId &&
                    it.threadKey == opened.threadKey &&
                    it.pr.id == opened.pr.id
            }
        }
    val row = current ?: opened
    val pr = row.pr
    val owner = hosts.firstOrNull { it.id == row.threadKey.host }
    val online =
        owner?.hasCurrentSnapshot == true &&
            effectiveHostConnection(owner.id, connection, connections, pairings) ==
                ConnectionState.Open
    val target =
        remember(current, online, hosts, connections, snapshots, generations) {
            if (online && current != null) board.target(current, store) else null
        }
    val attempt =
        attempts[pr.url]?.takeIf {
            it.row.threadKey == row.threadKey && it.row.hostId == row.hostId
        }
    val outcome = attempt?.outcome
    val obstacle =
        when {
            current == null ->
                "This pull request is no longer listed. Check GitHub for its current state."
            pr.mergeObstacle != null -> pr.mergeObstacle
            !online -> "Reconnect to the owning computer to merge or read logs."
            owner?.snapshot?.capabilities?.mergePr != true ->
                "Update River Pilot on the computer to merge or read logs."
            target == null -> "Waiting for a current dashboard."
            else -> null
        }
    var choosing by remember(target, attempt) { mutableStateOf(false) }
    // A periodic refresh changing only lastCheckedAt must not dismiss a loaded log.
    var log by
        remember(opened, target?.ownerGeneration, target?.sourceGeneration, pr.checkDetails) {
            mutableStateOf<PullRequestCheck?>(null)
        }
    val check = log
    val back = { if (check != null) log = null else dismiss() }
    Dialog(
        onDismissRequest = back,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Surface(Modifier.fillMaxSize(), color = RiverPilotPalette.page) {
            Column(Modifier.safeDrawingPadding().imePadding().padding(pagePadding)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        check?.name ?: "Pull request",
                        Modifier.weight(1f),
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 2,
                    )
                    TextButton(onClick = back, modifier = Modifier.testTag("pr-detail-done")) {
                        Text(if (check == null) "Done" else "Back")
                    }
                }
                if (check != null && target != null) {
                    CheckLogView(model, target, check)
                    return@Column
                }
                val checks = pr.checkDetails.orEmpty()
                LazyColumn(
                    Modifier.fillMaxSize().testTag("pr-detail"),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    item {
                        Caption(pr.url.removePrefix("https://github.com/").replace("/pull/", " #"))
                        Text(
                            pr.title.ifBlank { "Pull request" },
                            style = MaterialTheme.typography.headlineSmall,
                        )
                        Caption(listOfNotNull(pr.threadTitle, owner?.name).joinToString(" · "))
                        if (outcome != MergeOutcome.Merged) {
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Caption(pr.state.replaceFirstChar { it.uppercase() })
                                for (badge in pr.badges) BadgePill(badge)
                            }
                        }
                    }
                    item {
                        if (outcome != null) {
                            Text(
                                outcome.label,
                                Modifier.testTag("pr-merge-result"),
                                color = RiverPilotPalette.success,
                            )
                        } else {
                            Button(
                                onClick = { choosing = true },
                                enabled =
                                    target != null && obstacle == null && attempt?.pending != true,
                                modifier = Modifier.fillMaxWidth().testTag("pr-merge"),
                            ) {
                                Text(
                                    stringResource(
                                        if (attempt?.pending == true) R.string.pr_merging
                                        else R.string.pr_merge
                                    )
                                )
                            }
                            if (obstacle != null) Caption(obstacle)
                            else if (attempt?.pending == false)
                                Caption(stringResource(R.string.pr_merge_unconfirmed))
                        }
                        FlowRow {
                            if (githubPullRequest(pr.url, pr.number)) {
                                GithubLink(pr.url, "Open on GitHub")
                                CopyPrText(
                                    stringResource(R.string.pr_copy_link),
                                    pr.url,
                                    "pr-copy-link",
                                )
                            }
                            TextButton(
                                onClick = {
                                    dismiss()
                                    if (model.route != row.threadKey) model.open(row.threadKey)
                                }
                            ) {
                                Text("Open thread")
                            }
                        }
                    }
                    item {
                        SmallLabel("Checks")
                        Caption(
                            if (checks.isEmpty()) "No individual checks listed."
                            else
                                checks
                                    .groupingBy { it.result }
                                    .eachCount()
                                    .entries
                                    .joinToString(" · ") {
                                        "${it.value} ${it.key.name.lowercase()}"
                                    }
                        )
                    }
                    itemsIndexed(checks) { index, item ->
                        Column {
                            HorizontalDivider()
                            Text(item.name ?: "Check", style = MaterialTheme.typography.bodyLarge)
                            Caption(
                                item.result.name + if (item.required == true) " · Required" else ""
                            )
                            FlowRow {
                                if (item.result == PullRequestCheck.Result.Failed) {
                                    val named =
                                        !item.name.isNullOrBlank() &&
                                            checks.count { it.name == item.name } == 1
                                    TextButton(
                                        onClick = { log = item },
                                        enabled = target != null && named,
                                        modifier = Modifier.testTag("pr-check-$index"),
                                    ) {
                                        Text("View failed steps")
                                    }
                                }
                                item.link
                                    ?.takeIf { it.startsWith("https://github.com/") }
                                    ?.let { GithubLink(it, "Open check") }
                            }
                        }
                    }
                }
            }
        }
        if (choosing && target != null && obstacle == null) {
            MergeConfirmation(target, owner?.name.orEmpty(), onDismiss = { choosing = false }) {
                method ->
                if (choosing) {
                    choosing = false
                    model.mergePR(target, method)
                }
            }
        }
    }
}

@Composable
private fun CopyPrText(label: String, text: String, tag: String, sensitive: Boolean = false) {
    val context = LocalContext.current
    var copied by remember(text) { mutableStateOf(false) }
    LaunchedEffect(copied) {
        if (copied) {
            delay(1500)
            copied = false
        }
    }
    TextButton(
        onClick = {
            copied =
                runCatching {
                        val clip = ClipData.newPlainText(label, text)
                        if (sensitive && Build.VERSION.SDK_INT >= 33) {
                            clip.description.extras =
                                PersistableBundle().apply {
                                    putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                                }
                        }
                        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
                    }
                    .isSuccess
        },
        modifier = Modifier.testTag(tag),
    ) {
        Text(if (copied) stringResource(R.string.message_code_copied) else label)
    }
}

@Composable
private fun GithubLink(url: String, title: String) {
    val handler = LocalUriHandler.current
    var failed by remember(url) { mutableStateOf(false) }
    TextButton(onClick = { failed = runCatching { handler.openUri(url) }.isFailure }) {
        Text(title)
    }
    if (failed) SelectionContainer { Caption(url) }
}

@Composable
internal fun MergeConfirmation(
    target: PullRequestTarget,
    computer: String,
    onDismiss: () -> Unit,
    onConfirm: (MergeMethod) -> Unit,
) {
    var method by remember(target) { mutableStateOf(MergeMethod.Squash) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Merge pull request?") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
                Text(target.row.pr.title)
                Caption(target.row.pr.url)
                Text(
                    "$computer will ask GitHub to merge now, join the merge queue, or enable auto-merge when requirements pass. The branch may be deleted."
                )
                for (choice in MergeMethod.entries) {
                    Row(
                        Modifier.fillMaxWidth()
                            .heightIn(min = RiverPilotMetrics.touchTarget)
                            .selectable(
                                method == choice,
                                role = Role.RadioButton,
                                onClick = { method = choice },
                            )
                            .testTag("pr-method-${choice.wire}"),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RadioButton(selected = method == choice, onClick = null)
                        Text(choice.title, Modifier.padding(start = 8.dp))
                    }
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = { onConfirm(method) },
                modifier = Modifier.testTag("pr-merge-confirm"),
            ) {
                Text(method.title)
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
private fun CheckLogView(model: AppModel, target: PullRequestTarget, check: PullRequestCheck) {
    var log by remember { mutableStateOf<CheckLog?>(null) }
    var loading by remember { mutableStateOf(true) }
    var query by remember { mutableStateOf("") }
    LaunchedEffect(check) {
        try {
            log = model.dashboard.checkLog(target, check, model.store)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            log = null
        } finally {
            loading = false
        }
    }
    val content = log
    if (loading) CircularProgressIndicator()
    else if (content == null || content.lines.isEmpty()) {
        Caption("No log available for this check.")
        GithubLink(target.row.pr.url, "Open on GitHub")
    } else {
        if (content.truncated) Caption("Showing a shortened log.")
        val copyText = content.copyText
        if (copyText != null) {
            CopyPrText(
                stringResource(R.string.pr_copy_log),
                copyText,
                "pr-copy-log",
                sensitive = true,
            )
        } else Caption(stringResource(R.string.pr_log_oversized))
        val state = rememberLazyListState()
        var matches by remember { mutableStateOf<List<Int>>(emptyList()) }
        var selected by remember(query) { mutableIntStateOf(0) }
        LaunchedEffect(query) {
            val search = query.trim()
            matches =
                if (search.isEmpty()) emptyList()
                else
                    withContext(Dispatchers.Default) {
                        content.lines.indices.filter {
                            content.lines[it].contains(search, ignoreCase = true)
                        }
                    }
        }
        val line = matches.getOrNull(selected)
        LaunchedEffect(line) { if (line != null) state.scrollToItem(line) }
        OutlinedTextField(
            query,
            { query = it.take(128) },
            Modifier.fillMaxWidth(),
            singleLine = true,
            label = { Text("Find in log") },
        )
        if (query.isNotBlank())
            Row(verticalAlignment = Alignment.CenterVertically) {
                Caption(
                    if (matches.isEmpty()) "No matches" else "${selected + 1} of ${matches.size}"
                )
                if (matches.isNotEmpty()) {
                    TextButton(
                        onClick = { selected = (selected + matches.size - 1) % matches.size }
                    ) {
                        Text("Previous")
                    }
                    TextButton(onClick = { selected = (selected + 1) % matches.size }) {
                        Text("Next")
                    }
                }
            }
        SelectionContainer {
            LazyColumn(Modifier.fillMaxSize().testTag("pr-check-log"), state = state) {
                itemsIndexed(content.lines) { index, text ->
                    Text(
                        text,
                        fontFamily = FontFamily.Monospace,
                        style = MaterialTheme.typography.bodySmall,
                        color =
                            if (line == index) MaterialTheme.colorScheme.primary
                            else RiverPilotPalette.ink,
                    )
                }
            }
        }
    }
}
