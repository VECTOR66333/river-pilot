package ai.river.pilot

import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.DirectLink
import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.DirectRoute
import ai.river.pilot.kit.RelayClient
import ai.river.pilot.kit.RelayTiming
import ai.river.pilot.kit.RelayUpdate
import ai.river.pilot.kit.RiverPilotAddress
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.decode
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

private const val REFRESH_JOB = 1

/** Don't postpone the next check on each app launch. Android chooses when (or if) to run it. */
internal fun scheduleThreadRefresh(context: Context, wanted: Boolean) {
    val scheduler = context.getSystemService(JobScheduler::class.java) ?: return
    if (!wanted) {
        scheduler.cancel(REFRESH_JOB)
    } else if (scheduler.getPendingJob(REFRESH_JOB) == null) {
        val job =
            JobInfo.Builder(REFRESH_JOB, ComponentName(context, ThreadRefreshService::class.java))
                .setPeriodic(15 * 60_000L)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setPersisted(true)
                .build()
        try {
            scheduler.schedule(job)
        } catch (_: IllegalStateException) {
            // OS job quota exhausted. Try again next time the app comes to the front.
        }
    }
}

class ThreadRefreshService : JobService() {
    private val scope = CoroutineScope(Dispatchers.Main)
    private var active: Job? = null

    override fun onStartJob(params: JobParameters): Boolean {
        if (active != null) return false
        active =
            scope.launch {
                try {
                    val model = (application as RiverPilotApplication).refreshModel
                    if (model.alerts.enabled && model.connects && model.alerts.allowed()) {
                        model.refreshAlerts()
                    } else {
                        scheduleThreadRefresh(this@ThreadRefreshService, false)
                    }
                } finally {
                    if (active === coroutineContext[Job]) {
                        active = null
                        jobFinished(params, false)
                    }
                }
            }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val stopped = active
        active = null
        stopped?.cancel()
        return false
    }

    override fun onDestroy() {
        active = null
        scope.cancel()
        super.onDestroy()
    }
}

/** Like unpairOnce, use a key-only, non-migrating link. Never start a second writable store. */
internal suspend fun ThreadAlerts.fetchOnce(
    pair: DirectPairing,
    routes: (RiverPilotAddress) -> DirectRoute,
    timing: RelayTiming,
) {
    val link = DirectLink(pair, routes, moves = false) {}
    val relay =
        RelayClient(
            "wss://refresh.invalid/client",
            link,
            Dispatchers.Default.limitedParallelism(1),
            timing,
        )
    try {
        relay.start()
        while (true) {
            val update = relay.updates.receive() as? RelayUpdate.State ?: continue
            if (update.state is ConnectionState.Offline) return
            if (update.state != ConnectionState.Open) continue
            val raw =
                relay.callOn(
                    pair.hostId,
                    "snapshot",
                    buildJsonObject { put("retired", false) },
                    on = update,
                )
            val snapshot = withContext(Dispatchers.Default) { raw.decode<Snapshot>() }
            observe(pair, snapshot, true, { relay.openUpdate === update }) { id ->
                relay.callOn(pair.hostId, "transcript_page", pageArguments(id), on = update)
            }
            return
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        // One unreachable computer must not cancel the others. Leave its previous marks untouched.
    } finally {
        withContext(NonCancellable) { relay.close() }
    }
}
