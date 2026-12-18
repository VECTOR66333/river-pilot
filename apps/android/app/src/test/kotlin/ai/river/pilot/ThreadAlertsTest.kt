package ai.river.pilot

import ai.river.pilot.kit.Admission
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.DirectRoute
import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemState
import ai.river.pilot.kit.PairingClaim
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RelayRequest
import ai.river.pilot.kit.RiverPilotJson
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.TranscriptPage
import ai.river.pilot.kit.WebSocketConnection
import ai.river.pilot.kit.toJson
import ai.river.pilot.ui.FakeHostConnection
import ai.river.pilot.ui.fastRelayTiming
import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.app.job.JobScheduler
import android.content.Intent
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.LockSupport
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class ThreadAlertsTest {
    private val app
        get() = RuntimeEnvironment.getApplication() as Application

    private val notes
        get() =
            checkNotNull(app.getSystemService(NotificationManager::class.java)).activeNotifications

    private val jobs
        get() = checkNotNull(app.getSystemService(JobScheduler::class.java)).allPendingJobs

    private val pair =
        DirectPairing(
            "wss://127.0.0.1/client",
            ByteArray(32),
            "host-a",
            "Private computer",
            "device",
        )
    private val row =
        RiverPilotThread(
            "thread-42",
            "Private title",
            "/private",
            "m",
            Placement.Active,
            status = ThreadStatus.Running,
            unread = false,
        )
    private val waiting = row.copy(status = ThreadStatus.Waiting)
    private val finished = row.copy(status = ThreadStatus.Idle, unread = true)
    private val reply =
        Item(
            "item",
            threadId = row.id,
            kind = ItemKind.Assistant,
            text = "Private message",
            state = ItemState.Complete,
        )
    private val calls = CopyOnWriteArrayList<String>()
    private val connections = CopyOnWriteArrayList<FakeHostConnection>()
    private lateinit var model: AppModel
    @Volatile private var snapshot = snapshot(row)
    @Volatile private var latest = reply

    private fun snapshot(thread: RiverPilotThread) =
        Snapshot(listOf(thread), emptyList(), emptyList(), emptyMap())

    private fun newModel() =
        AppModel(
            app,
            network = {},
            timing = fastRelayTiming,
            routes = {
                object : DirectRoute {
                    override val hasConnectDeadline = false

                    override suspend fun admit(
                        request: RelayRequest,
                        claim: PairingClaim?,
                        confirm: (String) -> Unit,
                    ): Admission {
                        check(claim == null)
                        val socket = FakeHostConnection(pair.hostId, pair.hostName)
                        connections.add(socket)
                        val connection =
                            object : WebSocketConnection by socket {
                                override suspend fun send(text: String) {
                                    val args = RiverPilotJson.parseToJsonElement(text).jsonObject
                                    val call = args["call"]?.jsonPrimitive?.content ?: return
                                    calls.add(call)
                                    val result =
                                        when (call) {
                                            "snapshot" -> snapshot.toJson()
                                            "transcript_page" ->
                                                TranscriptPage(row.id, listOf(latest)).toJson()
                                            else -> return
                                        }
                                    socket.incoming.trySend(
                                        """{"type":"result","host":"${pair.hostId}","id":${args["id"]},"result":$result}"""
                                    )
                                }
                            }
                        return Admission(connection, pair)
                    }
                }
            },
        )

    @Before
    fun setUp() {
        PairingPreferences(app).save(pair)
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        model = newModel()
    }

    @After fun tearDown() = runBlocking { model.close() }

    private fun refresh(thread: RiverPilotThread) {
        snapshot = snapshot(thread)
        runBlocking { model.refreshAlerts() }
    }

    private fun settle(condition: () -> Boolean) {
        val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!condition()) {
            ShadowLooper.idleMainLooper()
            check(System.nanoTime() < end) { "Did not settle: $calls" }
            LockSupport.parkNanos(TimeUnit.MILLISECONDS.toNanos(1))
        }
    }

    @Test
    fun explicitOptInAndPermissionAreBothRequiredAndRevocationStopsChecks() {
        refresh(row)
        assertTrue(calls.isEmpty())
        assertTrue(jobs.isEmpty())
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        model.alerts.choose(true)
        assertFalse(model.alerts.enabled)
        assertTrue(jobs.isEmpty())
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        model.alerts.choose(true)
        model.alerts.reconcile()
        val job = jobs.single()
        assertTrue(job.isPeriodic && job.isPersisted && job.requiredNetwork != null)
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        refresh(row)
        assertTrue(calls.isEmpty())
        model.alerts.foreground()
        assertTrue(jobs.isEmpty())
        assertFalse(model.alerts.enabled)
    }

    @Test
    fun readOnlyColdChecksDeduplicateAcrossRestartsAndCancelOnUnpair() {
        model.alerts.choose(true)
        refresh(waiting)
        assertTrue(notes.isEmpty())
        refresh(row)
        refresh(waiting)
        val posted = notes.single()
        val note = posted.notification
        assertEquals(Notification.VISIBILITY_SECRET, note.visibility)
        assertTrue(note.actions.isNullOrEmpty())
        assertEquals(
            app.getString(R.string.thread_alert_attention),
            note.extras.getCharSequence(Notification.EXTRA_TEXT),
        )
        assertFalse(note.extras.toString().contains("Private"))
        val tap = shadowOf(note.contentIntent).savedIntent
        assertTrue(tap.extras == null && tap.data == null && note.contentIntent.isImmutable)
        assertFalse(tap.action.orEmpty().contains(row.id))
        assertTrue(connections.all { it.closed })
        assertTrue(model.store.hosts.value.isEmpty())
        runBlocking { model.close() }
        model = newModel()
        refresh(waiting)
        assertEquals(posted.tag, notes.single().tag)
        assertEquals(listOf("snapshot", "snapshot", "snapshot", "snapshot"), calls)
        model.forget(pair.hostId)
        assertTrue(notes.isEmpty() && jobs.isEmpty())
        assertFalse(model.alerts.enabled)
        model.alerts.open(tap)
        assertNull(model.route)
    }

    @Test
    fun confirmsUnreadReplyButNotAnFyiOrBackgroundText() {
        model.alerts.choose(true)
        refresh(row)
        latest = reply.copy(notification = true)
        refresh(finished)
        assertTrue(notes.isEmpty())
        refresh(row)
        latest = reply.copy(display = "background")
        refresh(finished)
        assertTrue(notes.isEmpty())
        refresh(row)
        latest = reply
        refresh(finished)
        assertEquals(
            app.getString(R.string.thread_alert_finished),
            notes.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT),
        )
        refresh(finished)
        assertEquals(3, calls.count { it == "transcript_page" })
        refresh(finished.copy(unread = false))
        assertTrue(notes.isEmpty())
    }

    @Test
    fun manuallyMarkingAnIdleThreadUnreadRequiresANewerReplyEvenAfterRestart() {
        model.alerts.choose(true)
        val read = finished.copy(unread = false)
        latest = reply.copy(seq = 42)
        refresh(read)
        runBlocking { model.close() }
        model = newModel()
        refresh(finished)
        assertTrue(notes.isEmpty())

        refresh(read)
        latest = reply.copy(id = "older", seq = 41)
        refresh(finished)
        assertTrue(notes.isEmpty())

        refresh(read)
        latest = reply.copy(id = "newer", seq = 43)
        refresh(finished)
        assertEquals(
            app.getString(R.string.thread_alert_finished),
            notes.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT),
        )
    }

    @Test
    fun readBaselineIsBoundedAndAMissingSampleCannotConfirmAnUnreadMark() = runBlocking {
        model.alerts.choose(true)
        val read = List(20) { finished.copy(id = "idle-$it", unread = false) }
        val pages = mutableListOf<String>()
        suspend fun observe(threads: List<RiverPilotThread>) {
            model.alerts.observe(pair, snapshot(row).copy(threads = threads), true, { true }) { id
                ->
                pages.add(id)
                TranscriptPage(id, listOf(reply.copy(threadId = id))).toJson()
            }
        }
        observe(read + row)
        assertEquals(4, pages.size)
        val skipped = read.first { it.id !in pages }
        pages.clear()
        observe(
            listOf(finished.copy(id = "new", unread = false), skipped.copy(unread = true), finished)
        )
        assertEquals(listOf(skipped.id, row.id, "new"), pages)
        assertEquals(1, notes.size)
    }

    @Test
    fun aReplyWithoutASequenceIsNotRepostedAfterMarkingUnread() {
        model.alerts.choose(true)
        refresh(row)
        refresh(finished)
        assertEquals(1, notes.size)
        refresh(finished.copy(unread = false))
        assertTrue(notes.isEmpty())
        refresh(finished)
        assertTrue(notes.isEmpty())
    }

    @Test
    fun onlyASingleUseTicketAndALiveOwnedRowCanNavigate() {
        model.alerts.choose(true)
        refresh(row)
        refresh(waiting)
        val tap = shadowOf(notes.single().notification.contentIntent).savedIntent
        model.start()
        model.alerts.open(Intent(tap).setAction(tap.action + "forged").putExtra("thread", row.id))
        settle { model.store.host(pair.hostId)?.hasCurrentSnapshot == true }
        assertNull(model.route)
        model.showSettings = true
        model.alerts.open(tap)
        settle { model.route != null }
        assertEquals(ThreadKey(pair.hostId, row.id), model.route)
        assertFalse(model.showSettings)
        model.back()
        val count = calls.count { it == "snapshot" }
        model.alerts.open(tap)
        ShadowLooper.idleMainLooper()
        assertNull(model.route)
        assertEquals(count, calls.count { it == "snapshot" })
    }

    @Test
    fun aVerifiedWarmTapDismissesTheOpenPullRequestDetail() {
        model.alerts.choose(true)
        refresh(row)
        refresh(waiting)
        val tap = shadowOf(notes.single().notification.contentIntent).savedIntent
        model.start()
        settle { model.store.host(pair.hostId)?.hasCurrentSnapshot == true }
        model.selectedPR =
            HostedPR(
                pair.hostId,
                DashboardPR(
                    id = "pr",
                    url = "https://github.com/example/project/pull/1",
                    number = 1,
                    threadId = "other-thread",
                    threadTitle = "Other thread",
                    title = "Other change",
                    state = "open",
                    autoMerge = false,
                ),
            )
        model.alerts.open(tap)
        settle { model.route == ThreadKey(pair.hostId, row.id) }
        assertNull(model.selectedPR)
    }

    @Test
    fun newerNavigationWinsWhileAColdTapIsWaitingForTheFirstSnapshot() {
        model.alerts.choose(true)
        refresh(row)
        refresh(waiting)
        val tap = shadowOf(notes.single().notification.contentIntent).savedIntent
        model.start()
        model.alerts.open(tap)
        model.select(AppTab.Search)
        settle { model.store.host(pair.hostId)?.hasCurrentSnapshot == true }
        assertEquals(AppTab.Search, model.selectedTab)
        assertNull(model.route)
    }

    @Test
    fun aPendingApprovalWinsOverUnreadAndOptOutClearsBothJobAndNotification() {
        model.alerts.choose(true)
        refresh(row)
        val approval = reply.copy(kind = ItemKind.Approval, state = ItemState.Pending)
        snapshot = snapshot(finished).copy(items = listOf(approval))
        runBlocking { model.refreshAlerts() }
        val note = notes.single().notification
        assertEquals(
            app.getString(R.string.thread_alert_attention),
            note.extras.getCharSequence(Notification.EXTRA_TEXT),
        )
        assertTrue(note.actions.isNullOrEmpty())
        assertFalse("transcript_page" in calls)
        model.alerts.choose(false)
        assertTrue(notes.isEmpty() && jobs.isEmpty())
        model.alerts.choose(true)
        refresh(waiting)
        assertTrue(notes.isEmpty())
    }

    @Test
    fun aForegroundReadingAdvancesTheBaselineWithoutPostingAndALatePageCannotWrite() = runBlocking {
        model.alerts.choose(true)
        model.alerts.observe(pair, snapshot(row), false, { true }) { error("no page") }
        model.alerts.foreground()
        model.alerts.observe(pair, snapshot(waiting), true, { true }) { error("no page") }
        assertTrue(notes.isEmpty())
        model.alerts.background()
        model.alerts.observe(pair, snapshot(waiting), true, { true }) { error("no page") }
        assertTrue(notes.isEmpty())
        var current = true
        model.alerts.observe(pair, snapshot(finished), true, { current }) {
            current = false
            TranscriptPage(row.id, listOf(reply)).toJson()
        }
        assertTrue(notes.isEmpty())
        model.alerts.observe(pair, snapshot(finished), true, { true }) {
            TranscriptPage(row.id, listOf(reply), stale = JsonObject(emptyMap())).toJson()
        }
        assertTrue(notes.isEmpty())
        model.alerts.observe(pair, snapshot(row), true, { true }) { error("no page") }
        model.alerts.observe(pair, snapshot(finished), true, { true }) {
            TranscriptPage(row.id, listOf(reply)).toJson()
        }
        assertEquals(1, notes.size)
    }

    @Test
    fun retiredAfterPostingDoesNotNavigate() {
        model.alerts.choose(true)
        refresh(row)
        refresh(waiting)
        val tap = shadowOf(notes.single().notification.contentIntent).savedIntent
        snapshot = snapshot(waiting.copy(placement = Placement.Retired))
        model.start()
        model.alerts.open(tap)
        settle { model.store.host(pair.hostId)?.hasCurrentSnapshot == true }
        assertNull(model.route)
    }

    @Test
    fun foregroundCancelsAnOutstandingJobAndRejectsFurtherBackgroundWork() = runBlocking {
        model.alerts.choose(true)
        val entered = CompletableDeferred<Unit>()
        val blocked = CompletableDeferred<Unit>()
        val work = launch {
            model.alerts.refresh(
                fetch = {
                    entered.complete(Unit)
                    blocked.await()
                },
                release = { error("must not release foreground connections") },
            )
        }
        entered.await()
        model.alerts.foreground()
        work.join()
        assertTrue(work.isCancelled)
        model.refreshAlerts()
        assertTrue(calls.isEmpty())
    }
}
