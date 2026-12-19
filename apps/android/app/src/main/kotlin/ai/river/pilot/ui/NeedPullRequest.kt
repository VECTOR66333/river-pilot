package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.MergeAttempt
import ai.river.pilot.kit.MergeMethod
import ai.river.pilot.kit.Need
import ai.river.pilot.kit.NeedCard
import ai.river.pilot.kit.PullRequestBadge
import ai.river.pilot.kit.PullRequestCheck
import ai.river.pilot.kit.PullRequestStage
import ai.river.pilot.kit.PullRequestTarget
import ai.river.pilot.kit.badges
import ai.river.pilot.kit.githubPullRequest
import ai.river.pilot.kit.mergeObstacle
import ai.river.pilot.kit.stage
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.currentStateAsState
import java.time.Instant
import kotlinx.coroutines.delay

internal val Need.pullRequestLink: String?
    get() =
        link?.takeIf {
            isPullRequest &&
                githubPullRequest(it, pr?.number) &&
                (url.isEmpty() || url.equals(it, ignoreCase = true))
        }

/** A dashboard can report another computer's PR. Match the owner, not the reporter. */
internal fun NeedCard.matches(row: HostedPR): Boolean =
    row.threadKey == threadKey &&
        row.pr.url == need.pullRequestLink &&
        githubPullRequest(row.pr.url, row.pr.number)

/** The detail page can arm auto-merge. The inbox shortcut is only for a ready PR. */
internal fun NeedCard.readyToMerge(row: HostedPR): Boolean {
    val summary = need.pr ?: return false
    if (
        !matches(row) ||
            need.dismissed ||
            need.kind != "pr_approval" ||
            summary.readyToMerge != true ||
            summary.isDraft == true ||
            (summary.state != null && !summary.state.equals("open", ignoreCase = true)) ||
            (summary.checks != null && summary.checks !in listOf("passed", "passing")) ||
            summary.reviewDecision in listOf("CHANGES_REQUESTED", "REVIEW_REQUIRED")
    )
        return false
    val pr = row.pr
    if (
        pr.number == null ||
            pr.title.isBlank() ||
            pr.stage != PullRequestStage.Ready ||
            pr.mergeObstacle != null ||
            PullRequestBadge.Passing !in pr.badges
    )
        return false
    // Match the host's readiness rule: without required checks every check counts.
    val checks = pr.checkDetails.orEmpty()
    val required = checks.any { it.required == true }
    return checks.none {
        (!required || it.required == true) &&
            (it.result == PullRequestCheck.Result.Failed ||
                it.result == PullRequestCheck.Result.Pending)
    }
}

// The host expires an observation after ten minutes (needs_human::pr_kind).
internal fun DashboardPR.expiration(): Long? =
    lastCheckedAt?.let {
        runCatching { Instant.parse(it).plusSeconds(600).toEpochMilli() }.getOrNull()
    }

@Composable
internal fun freshChecks(expires: Long?): Boolean {
    if (expires == null) return false
    // A delay can pause in deep sleep. Recheck wall time when the screen resumes.
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateAsState()
    var expired by remember(expires) { mutableStateOf(false) }
    LaunchedEffect(expires, lifecycle) {
        delay(expires - System.currentTimeMillis())
        expired = true
    }
    return !expired && expires > System.currentTimeMillis()
}

@Composable
internal fun NeedPullRequest(model: AppModel, card: NeedCard, reachable: Boolean) {
    val store = model.store
    val board = model.dashboard
    val hosts by store.hosts.collectAsStateWithLifecycle()
    val connection by store.connection.collectAsStateWithLifecycle()
    val connections by store.hostConnections.collectAsStateWithLifecycle()
    val pairings by model.pairingStatuses.collectAsStateWithLifecycle()
    val snapshots by board.snapshots.collectAsStateWithLifecycle()
    val generations by board.currentGenerations.collectAsStateWithLifecycle()
    val attempts by board.merges.collectAsStateWithLifecycle()
    val row =
        remember(card, hosts, snapshots) { board.pullRequests(store).singleOrNull(card::matches) }
    val attempt = card.need.pullRequestLink?.let { attempts[it] }?.takeIf { card.matches(it.row) }
    val outcome = attempt?.outcome
    if (outcome != null) {
        Text(outcome.label, Modifier.testTag("pr-merge-result"), color = RiverPilotPalette.success)
        return
    }
    fun online(id: String) =
        effectiveHostConnection(id, connection, connections, pairings) == ConnectionState.Open
    val source = hosts.firstOrNull { it.id == row?.hostId }
    val expires = remember(row?.pr?.lastCheckedAt) { row?.pr?.expiration() }
    val fresh = freshChecks(expires)
    if (
        row == null ||
            !reachable ||
            source?.hasCurrentSnapshot != true ||
            generations[source.id] != source.syncGeneration ||
            !online(source.id) ||
            !online(card.hostId)
    ) {
        Caption(stringResource(R.string.pr_status_unavailable))
        return
    }
    NeedPullRequestContent(
        card,
        row,
        fresh,
        attempt,
        targetForRow = { board.target(row, store) },
    ) { target, method ->
        // Needs and dashboard refresh independently. Recheck both before dispatch, even if
        // Compose has not yet removed a stale dialog. DashboardStore.merge rechecks target.
        val current =
            store.needs.value[card.hostId]?.needs?.singleOrNull {
                it.threadId == card.need.threadId && it.id == card.need.id
            }
        if (
            current == card.need &&
                card.hostId in store.needsCurrent.value &&
                expires != null &&
                expires > System.currentTimeMillis()
        ) {
            model.mergePR(target, method)
        }
    }
}

@Composable
internal fun NeedPullRequestContent(
    card: NeedCard,
    row: HostedPR,
    fresh: Boolean,
    attempt: MergeAttempt?,
    targetForRow: () -> PullRequestTarget?,
    confirm: (PullRequestTarget, MergeMethod) -> Unit,
) {
    val pr = row.pr
    Caption(pr.url.removePrefix("https://github.com/").replace("/pull/", " #"))
    if (pr.title.isNotBlank() && pr.title != card.need.title)
        Text(pr.title, style = MaterialTheme.typography.titleSmall)
    if (!fresh) {
        Caption(stringResource(R.string.pr_status_unavailable))
        return
    }
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        for (badge in pr.badges) BadgePill(badge)
    }
    if (!card.readyToMerge(row)) return
    val target = targetForRow() ?: return
    var choosing by remember(card, target, attempt) { mutableStateOf(false) }
    Button(
        onClick = { choosing = true },
        enabled = attempt?.pending != true,
        modifier = Modifier.testTag("merge-need-${card.need.id}"),
    ) {
        Text(
            stringResource(if (attempt?.pending == true) R.string.pr_merging else R.string.pr_merge)
        )
    }
    if (attempt?.pending == false) Caption(stringResource(R.string.pr_merge_unconfirmed))
    if (choosing) {
        MergeConfirmation(target, card.hostName, onDismiss = { choosing = false }) { method ->
            if (!choosing) return@MergeConfirmation
            choosing = false
            confirm(target, method)
        }
    }
}
