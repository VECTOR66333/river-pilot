package ai.river.pilot

import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemState
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.TranscriptPage
import ai.river.pilot.kit.toJson
import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.app.job.JobScheduler
import android.content.Context
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class ThreadAlertPolicyTest {
    private val app
        get() = RuntimeEnvironment.getApplication() as Application

    private val notes
        get() =
            checkNotNull(app.getSystemService(NotificationManager::class.java)).activeNotifications

    private val jobs
        get() = checkNotNull(app.getSystemService(JobScheduler::class.java)).allPendingJobs

    private val first = ThreadKey("host-a", "same")
    private val second = ThreadKey("host-b", first.thread)
    private val running =
        RiverPilotThread(
            first.thread,
            "Private",
            "/private",
            "m",
            Placement.Active,
            status = ThreadStatus.Running,
            unread = false,
        )
    private val waiting = running.copy(status = ThreadStatus.Waiting)
    private val finished = running.copy(status = ThreadStatus.Idle, unread = true)
    private lateinit var model: AppModel
    private val alerts
        get() = model.alerts

    private val pages = mutableListOf<String>()

    private fun newModel() = AppModel(app, network = {}, routes = { error("No live routes") })

    @Before
    fun setUp() {
        PairingPreferences(app)
            .saveAll(
                listOf(first, second).map {
                    DirectPairing(
                        "wss://127.0.0.1/client",
                        ByteArray(32),
                        it.host,
                        "Computer",
                        "phone",
                    )
                }
            )
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        model = newModel()
    }

    @After fun tearDown() = runBlocking { model.close() }

    private fun observe(
        vararg rows: RiverPilotThread,
        key: ThreadKey = first,
        attention: Map<String, Int> = emptyMap(),
        replyId: String = "item",
        onPage: () -> Unit = {},
    ) = runBlocking {
        val snapshot = Snapshot(rows.toList(), emptyList(), emptyList(), attention)
        alerts.observe(checkNotNull(model.pairingFor(key.host)), snapshot, true, { true }) { id ->
            pages.add(id)
            onPage()
            val reply =
                Item(
                    replyId,
                    threadId = id,
                    kind = ItemKind.Assistant,
                    text = "Private",
                    state = ItemState.Complete,
                )
            TranscriptPage(id, listOf(reply)).toJson()
        }
    }

    private fun assertNote(text: Int) {
        assertEquals(
            app.getString(text),
            notes.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT),
        )
    }

    @Test
    fun existingOptInKeepsBothCategoriesAndIndependentChoicesSurviveRestart() {
        runBlocking { model.close() }
        val prefs = app.getSharedPreferences("thread-alerts", Context.MODE_PRIVATE)
        prefs.edit().putBoolean("enabled", true).apply()
        model = newModel()
        assertTrue(alerts.enabled && alerts.needsYou && alerts.finishedReplies)
        alerts.categories(needsYou = true, finishedReplies = false)
        alerts.choose(first, ThreadAlertChoice.Mute)
        runBlocking { model.close() }
        model = newModel()
        assertTrue(prefs.getBoolean("enabled", false))
        assertTrue(alerts.needsYou)
        assertFalse(alerts.finishedReplies)
        assertEquals(ThreadAlertChoice.Mute, alerts.choice(first))
        assertEquals(ThreadAlertChoice.Default, alerts.choice(second))
        alerts.forget(checkNotNull(model.pairingFor(first.host)))
        assertEquals(ThreadAlertChoice.Default, alerts.choice(first))
    }

    @Test
    fun enablingFinishedRepliesSamplesUnchangedReadThreads() {
        alerts.choose(true)
        alerts.categories(needsYou = true, finishedReplies = false)
        observe(finished.copy(unread = false))
        alerts.categories(needsYou = true, finishedReplies = true)
        verifyFirstNewReply()
    }

    @Test
    fun reenabledReadThreadsAreSampledAcrossBoundedObservations() {
        val rows = (1..6).map { finished.copy(id = "reader-$it", unread = false) }
        alerts.choose(true)
        alerts.categories(needsYou = true, finishedReplies = false)
        observe(*rows.toTypedArray())
        alerts.categories(needsYou = true, finishedReplies = true)
        observe(*rows.toTypedArray())
        assertEquals(4, pages.size)
        val deferred = rows.first { it.id !in pages }
        observe(*rows.toTypedArray())
        assertEquals(rows.map { it.id }.toSet(), pages.toSet())
        assertTrue(notes.isEmpty())
        observe(deferred.copy(unread = true), replyId = "later")
        assertNote(R.string.thread_alert_finished)
    }

    @Test
    fun unmutingSamplesUnchangedReadThreads() {
        alerts.choose(true)
        alerts.choose(first, ThreadAlertChoice.Mute)
        observe(finished.copy(unread = false))
        alerts.choose(first, ThreadAlertChoice.Default)
        verifyFirstNewReply()
    }

    private fun verifyFirstNewReply() {
        observe(finished.copy(unread = false))
        assertEquals(listOf(first.thread), pages)
        assertTrue(notes.isEmpty())
        observe(finished, replyId = "new")
        assertNote(R.string.thread_alert_finished)
        observe(finished.copy(unread = false), replyId = "new")
        observe(finished, replyId = "new")
        assertTrue(notes.isEmpty())
    }

    @Test
    fun replyStillArrivesWhenConcurrentAttentionIsDisabled() {
        alerts.choose(true)
        alerts.categories(needsYou = false, finishedReplies = true)
        observe(running)
        observe(finished, attention = mapOf(first.thread to 1))
        assertNote(R.string.thread_alert_finished)
        observe(finished)
        assertNote(R.string.thread_alert_finished)
        observe(running)
        assertTrue(notes.isEmpty())
    }

    @Test
    fun switchingCategoriesCancelsOnlySuppressedTicketsWithoutReplayingEitherEdge() {
        alerts.choose(true)
        val reply = finished.copy(id = "reply")
        observe(running, running.copy(id = reply.id))
        observe(waiting, reply)
        assertEquals(2, notes.size)
        alerts.categories(needsYou = true, finishedReplies = false)
        assertNote(R.string.thread_alert_attention)
        observe(running)
        pages.clear()
        observe(waiting, reply, finished.copy(id = "read", unread = false))
        assertTrue(pages.isEmpty())
        assertNote(R.string.thread_alert_attention)
        alerts.categories(needsYou = false, finishedReplies = true)
        assertTrue(notes.isEmpty())
        observe(waiting, reply)
        assertTrue(notes.isEmpty())
        observe(running)
        observe(waiting, finished.copy(id = "another"))
        assertNote(R.string.thread_alert_finished)
        assertEquals(listOf("another"), pages)
    }

    @Test
    fun muteIsScopedToTheComputerAndResetDoesNotReplayOldRequests() {
        alerts.choose(true)
        alerts.choose(first, ThreadAlertChoice.Mute)
        observe(running)
        observe(running, key = second)
        observe(finished)
        assertTrue(pages.isEmpty())
        observe(waiting)
        assertTrue(notes.isEmpty())
        observe(waiting, key = second)
        assertNote(R.string.thread_alert_attention)
        alerts.choose(first, ThreadAlertChoice.Default)
        observe(waiting)
        assertEquals(1, notes.size)
        observe(running)
        observe(waiting)
        assertEquals(2, notes.size)
        alerts.choose(first, ThreadAlertChoice.Mute)
        assertEquals(1, notes.size)
    }

    @Test
    fun onlyAlwaysChecksItsComputerWhenBothDefaultsAreOffAndReportsQuietTurnEndsOnce() {
        alerts.choose(true)
        alerts.categories(needsYou = false, finishedReplies = false)
        assertTrue(jobs.isEmpty())
        alerts.choose(first, ThreadAlertChoice.Always)
        assertEquals(1, jobs.size)
        val checked = mutableListOf<String>()
        runBlocking { alerts.refresh({ checked.add(it.hostId) }, {}) }
        assertEquals(listOf(first.host), checked)
        observe(running)
        observe(waiting, waiting.copy(id = "other"))
        assertNote(R.string.thread_alert_attention)
        observe(running)
        observe(finished, finished.copy(id = "other"))
        assertNote(R.string.thread_alert_finished)
        assertEquals(listOf(first.thread), pages)
        observe(running)
        observe(finished.copy(unread = false))
        assertNote(R.string.thread_alert_turn)
        val tag = notes.single().tag
        observe(finished.copy(unread = false), waiting.copy(id = "other"))
        assertEquals(tag, notes.single().tag)
        observe(running)
        observe(running.copy(status = ThreadStatus.Killed))
        assertNote(R.string.thread_alert_stopped)
        alerts.choose(first, ThreadAlertChoice.Default)
        assertTrue(notes.isEmpty() && jobs.isEmpty())
        runBlocking { alerts.refresh({ error("No fetch") }, {}) }
    }

    @Test
    fun alwaysCannotBypassOptInOrRevokedPermission() {
        alerts.choose(first, ThreadAlertChoice.Always)
        assertFalse(alerts.enabled)
        assertTrue(jobs.isEmpty())
        observe(running)
        observe(waiting)
        assertTrue(notes.isEmpty())
        alerts.choose(true)
        observe(running)
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        observe(waiting)
        assertTrue(notes.isEmpty())
        runBlocking { alerts.refresh({ error("No fetch") }, {}) }
        alerts.foreground()
        assertFalse(alerts.enabled)
        assertTrue(jobs.isEmpty())
        assertEquals(ThreadAlertChoice.Always, alerts.choice(first))
    }

    @Test
    fun mutingWhileAReplyPageIsPendingSuppressesTheLatePost() {
        alerts.choose(true)
        observe(running)
        observe(finished) { alerts.choose(first, ThreadAlertChoice.Mute) }
        assertEquals(listOf(first.thread), pages)
        assertTrue(notes.isEmpty())
    }
}
