package ai.river.pilot.kit

import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** The dashboard without rows of threads this phone knows are gone. */
fun MobileDashboard.visible(
    store: ThreadStore,
    sourceHost: String,
): MobileDashboard {
    val threads =
        store.hosts.value
            .mapNotNull { host -> host.snapshot?.let { snapshot -> host.id to snapshot.owned } }
            .toMap()

    fun removed(
        id: String,
        host: String?,
    ): Boolean = store.isDeleted(id) || threads[host ?: sourceHost]?.let { id !in it } == true
    val kept = prs.filterNot { removed(it.threadId, it.threadHost) }
    return copy(
        prs = kept,
        history = history.filterNot { removed(it.threadId, it.threadHost) },
        totalPRs = totalPRs - (prs.size - kept.size),
    )
}

/**
 * Each host's cached PR index and recent work log, as the iOS `DashboardStore`
 * keeps them. Call it on the dispatcher the `ThreadStore` runs on.
 */
class DashboardStore {
    private val snapshotsFlow = MutableStateFlow<Map<String, MobileDashboard>>(emptyMap())
    private val errorsFlow = MutableStateFlow<Map<String, String>>(emptyMap())
    private val loading = HashSet<String>()
    private val timestampedSources = HashSet<String>()
    private val generations = MutableStateFlow<Map<String, Int>>(emptyMap())
    private val attempts = MutableStateFlow<Map<String, MergeAttempt>>(emptyMap())
    val currentGenerations: StateFlow<Map<String, Int>> = generations
    val merges: StateFlow<Map<String, MergeAttempt>> = attempts

    val snapshots: StateFlow<Map<String, MobileDashboard>> = snapshotsFlow
    val errors: StateFlow<Map<String, String>> = errorsFlow

    fun forget(hostId: String) {
        timestampedSources.remove(hostId)
        generations.value = generations.value - hostId
        snapshotsFlow.value = snapshotsFlow.value - hostId
        errorsFlow.value = errorsFlow.value - hostId
        attempts.value = attempts.value.filterValues { it.row.hostId != hostId && it.row.threadKey.host != hostId }
    }

    private fun current(computer: HostState?): Boolean = computer != null && computer.hasCurrentSnapshot &&
        computer.id !in errorsFlow.value && generations.value[computer.id] == computer.syncGeneration

    fun snapshot(
        host: HostState,
        store: ThreadStore,
    ): MobileDashboard? {
        val board = snapshotsFlow.value[host.id]?.visible(store, host.id) ?: return null

        // A linked copy can outlive either computer's dashboard. Derive freshness at read time
        // so an owner recovery also restores replicas whose contents haven't changed.
        val sourceCurrent = current(host)
        return board.copy(prs = board.prs.map { pr ->
            if (sourceCurrent && (pr.threadHost == null || current(store.host(pr.threadHost)))) pr
            else pr.copy(checkUnavailable = true)
        })
    }

    /**
     * The newest copy of each open PR across hosts, unless a host saw it
     * merged or closed after that copy was checked: the rule the desktop
     * status board applies to its linked hosts.
     */
    fun pullRequests(store: ThreadStore): List<HostedPR> {
        val byUrl = HashMap<String, HostedPR>()
        for (host in store.hosts.value.sortedBy { it.id }) {
            for (pr in snapshot(host, store)?.prs.orEmpty()) {
                val previous = byUrl[pr.url]
                if (previous != null) {
                    val order = previous.pr.lastCheckedAt.orEmpty().compareTo(pr.lastCheckedAt.orEmpty())
                    if (order > 0) continue
                    if (order == 0) {
                        // A cached replica's local refresh failure is not a GitHub error.
                        val live = current(host)
                        if (live != current(store.host(previous.hostId))) {
                            if (!live) continue
                        } else {
                            // A failed GitHub poll retains the last success time. A tied clean
                            // copy cannot clear that failure or a conflict an older host omits.
                            val addsBlocker = previous.pr.statusProblem == null && pr.statusProblem != null
                            if (!addsBlocker) continue
                        }
                    }
                }
                byUrl[pr.url] = HostedPR(host.id, pr)
            }
        }
        val settled = newestSettled(snapshotsFlow.value.values.flatMap { it.settled.orEmpty() })
        return byUrl.values.filterNot { settled[it.pr.url]?.settles(it.pr) == true }.sortedBy { it.pr.url }
    }

    /** Never substitute the dashboard's host for a missing owner or retarget a confirmation. */
    fun target(row: HostedPR, store: ThreadStore): PullRequestTarget? {
        val pr = row.pr
        if (!githubPullRequest(pr.url, pr.number)) return null
        val source = store.host(row.hostId) ?: return null
        if (!source.hasCurrentSnapshot || source.snapshot?.capabilities?.dashboard != true ||
            generations.value[source.id] != source.syncGeneration ||
            (store.hostConnections.value[source.id] ?: store.connection.value) != ConnectionState.Open) return null
        val generation = store.host(row.threadKey.host)?.syncGeneration ?: return null
        val owner = store.currentOwner(row.threadKey, generation) ?: return null
        if (owner.snapshot?.capabilities?.mergePr != true || row !in pullRequests(store)) return null
        return PullRequestTarget(row, source.syncGeneration, generation)
    }

    suspend fun checkLog(target: PullRequestTarget, check: PullRequestCheck, store: ThreadStore): CheckLog? {
        val row = target.row
        val name = check.name?.takeIf { it.isNotBlank() } ?: return null
        if (check.result != PullRequestCheck.Result.Failed || row.pr.checkDetails?.singleOrNull { it.name == name } != check ||
            target != target(row, store)) return null
        val args = buildJsonObject {
            put("threadId", row.threadKey.thread)
            put("url", row.pr.url)
            put("check", name)
        }
        val reply = store.callOwner(row.threadKey, target.ownerGeneration, "pr_check_log", args)
        val log = withContext(Dispatchers.Default) { CheckLog.decode(reply, name) }
        return log.takeIf { target == target(row, store) }
    }

    /** Only legacy direct dashboards may omit timestamps. Refreshing or reopening a row must not reset this evidence. */
    fun allowsUntimedMerge(row: HostedPR): Boolean =
        row.pr.lastCheckedAt == null && row.hostId == row.threadKey.host && row.hostId !in timestampedSources

    suspend fun merge(confirmed: PullRequestTarget, method: MergeMethod, store: ThreadStore) {
        val row = confirmed.row
        val url = row.pr.url
        if (row.pr.lastCheckedAt == null && !allowsUntimedMerge(row)) return
        val prior = attempts.value[url]
        if (prior?.pending == true || prior?.outcome != null || row.pr.mergeObstacle != null || confirmed != target(row, store)) return
        val pending = MergeAttempt(row, pending = true)
        attempts.value = attempts.value + (url to pending)
        var outcome: MergeOutcome? = null
        try {
            val args = buildJsonObject {
                put("threadId", row.threadKey.thread)
                put("url", url)
                put("method", method.wire)
            }
            outcome = MergeOutcome.decode(store.callOwner(row.threadKey, confirmed.ownerGeneration, "merge_pr", args), url)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A lost reply is not evidence of a merge. Refresh, but never resend.
        } finally {
            if (attempts.value[url] === pending) {
                val owner = snapshots.value[row.threadKey.host]?.prs?.firstOrNull { it.url == url }
                val completed = MergeAttempt(row, pending = false, outcome, ownerObservation = owner?.observation())
                attempts.value = attempts.value + (url to completed)
            }
        }
        if (outcome != null) snapshotsFlow.value = snapshotsFlow.value.mapValues { it.value.withMergeResults() }
        refresh(store)
    }

    /** A slow dashboard answer must not undo a confirmed outcome, including on another host. */
    private fun MobileDashboard.withMergeResults(): MobileDashboard {
        if (attempts.value.isEmpty()) return this
        val updated = prs.mapNotNull { pr ->
            when (attempts.value[pr.url]?.outcome) {
                MergeOutcome.Merged -> null
                MergeOutcome.Queued -> pr.copy(mergeQueue = "queued")
                MergeOutcome.Armed -> pr.copy(autoMerge = true)
                null -> pr
            }
        }
        return copy(prs = updated, totalPRs = (totalPRs - (prs.size - updated.size)).coerceAtLeast(0))
    }

    private fun DashboardPR.observation(): Instant? = lastCheckedAt?.let { runCatching { Instant.parse(it) }.getOrNull() }

    private fun newestSettled(observations: List<SettledPR>): Map<String, SettledPR> {
        val newest = HashMap<String, SettledPR>()
        for (row in observations) {
            val previous = newest[row.url]
            if (previous == null || (previous.lastCheckedAt ?: "") < (row.lastCheckedAt ?: "")) newest[row.url] = row
        }
        return newest
    }

    private val openUrls: Set<String> get() = snapshotsFlow.value.values.flatMapTo(HashSet()) { board -> board.prs.map { it.url } }

    private data class RefreshKey(
        val connection: ConnectionState,
        val revision: Int,
        val hosts: List<Triple<String, Boolean, Int>>,
    )

    /** Refreshes reactively when the hosts or their records change, and every 30 seconds, until cancelled. */
    suspend fun follow(store: ThreadStore) = coroutineScope {
        val changes = Channel<Unit>(Channel.CONFLATED)
        val watcher = launch {
            combine(store.connection, store.dashboardRevision, store.hosts) { connection, revision, hosts ->
                RefreshKey(connection, revision, hosts.map { Triple(it.id, it.online, it.syncGeneration) })
            }.distinctUntilChanged().collect { changes.trySend(Unit) }
        }
        try {
            while (true) {
                withTimeoutOrNull(30_000) { changes.receive() }
                refresh(store)
            }
        } finally {
            watcher.cancel()
        }
    }

    /**
     * Asks every online host for its dashboard and to settle the open PR
     * URLs held from all hosts. When an answer lists a URL no host was asked
     * about, every host is asked once more, so a merge one host saw retires
     * an open copy another host listed in the same refresh.
     */
    suspend fun refresh(store: ThreadStore) {
        var asked: Set<String>? = null
        repeat(2) {
            val open = openUrls
            if (asked?.containsAll(open) == true) return
            asked = open
            if (store.connection.value != ConnectionState.Open) return
            val hosts = store.hosts.value.filter { it.online && it.snapshot?.capabilities?.dashboard == true }
            val urls = open.sorted()
            val batches = if (urls.isEmpty()) listOf(emptyList()) else urls.chunked(1000)
            coroutineScope {
                for (host in hosts) launch { for (batch in batches) refresh(host, batch, store) }
            }
        }
    }

    private suspend fun refresh(
        host: HostState,
        open: List<String>,
        store: ThreadStore,
    ) {
        if (!loading.add(host.id)) return
        try {
            val atRequest = attempts.value
            val result = store.dashboard(host.id, open)
            val current = store.host(host.id)
            if (current == null || current.syncGeneration != host.syncGeneration) return
            if (result.prs.any { it.lastCheckedAt != null }) timestampedSources.add(host.id)
            val observations = snapshotsFlow.value[host.id]?.settled.orEmpty() + result.settled.orEmpty()
            var settled = newestSettled(observations).values.sortedBy { it.url }
            if (settled.size > SETTLED_LIMIT) {
                val listed = openUrls + result.prs.map { it.url }
                settled = settled.filter { it.url in listed }
            }
            // A newer observation can supersede queued/armed (for example, queue ejection).
            for (pr in result.prs) {
                val previous = attempts.value[pr.url] ?: continue
                if (host.id != previous.row.threadKey.host) continue
                val checkedAt = pr.observation() ?: continue
                if (previous.ownerObservation != null && checkedAt <= previous.ownerObservation) continue
                val superseded = when (previous.outcome) {
                    MergeOutcome.Merged, null -> continue
                    MergeOutcome.Queued -> pr.mergeQueue != "queued"
                    MergeOutcome.Armed -> !pr.autoMerge
                }
                // merge_pr records the owner's PR before returning. Only an owner read
                // started afterwards can supersede it. An in-flight read still advances
                // the owner's watermark so a later cached copy cannot undo confirmation.
                attempts.value = if (atRequest[pr.url] === previous && superseded) {
                    attempts.value - pr.url
                } else {
                    attempts.value + (pr.url to previous.copy(ownerObservation = checkedAt))
                }
            }
            snapshotsFlow.value = snapshotsFlow.value + (host.id to result.copy(settled = settled).visible(store, current.id).withMergeResults())
            generations.value = generations.value + (host.id to host.syncGeneration)
            errorsFlow.value = errorsFlow.value - host.id
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (store.host(host.id)?.syncGeneration != host.syncGeneration) return
            generations.value = generations.value - host.id
            errorsFlow.value = errorsFlow.value + (host.id to (failure.message ?: failure.toString()))
        } finally {
            loading.remove(host.id)
        }
    }

    internal companion object {
        const val SETTLED_LIMIT = 1000
    }
}
