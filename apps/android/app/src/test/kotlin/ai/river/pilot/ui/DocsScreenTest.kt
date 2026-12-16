package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.AppRoute
import ai.river.pilot.AppTab
import ai.river.pilot.PairingPreferences
import ai.river.pilot.kit.Admission
import ai.river.pilot.kit.Capabilities
import ai.river.pilot.kit.Direct
import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.DirectRefusal
import ai.river.pilot.kit.DirectRoute
import ai.river.pilot.kit.Lookup
import ai.river.pilot.kit.PairingClaim
import ai.river.pilot.kit.RelayClient
import ai.river.pilot.kit.RelayRequest
import ai.river.pilot.kit.RiverPilotAddress
import ai.river.pilot.kit.RiverPilotJson
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.WebSocketConnection
import android.app.Application
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class DocsScreenTest {
    @get:Rule val compose = createComposeRule()
    private val models = mutableListOf<AppModel>()
    private val app
        get() = RuntimeEnvironment.getApplication() as Application

    private val hostId = "83ab6e39-a99e-4611-b8a1-aa01cabb3f9e"
    private val pairing =
        DirectPairing(
            null,
            RiverPilotAddress.Iroh(
                "a".repeat(64),
                listOf("https://relay.example/"),
                Lookup.Public,
                listOf("192.0.2.1:7842"),
            ),
            hostId,
            "Studio Mac",
            "dev-mac",
        )

    @After
    fun tearDown() {
        runBlocking { models.forEach { it.close() } }
        models.clear()
    }

    private fun track(model: AppModel): AppModel = model.also { models.add(it) }

    private fun settled(check: () -> Boolean) =
        compose.waitUntil(10_000) {
            ShadowLooper.idleMainLooper()
            check()
        }

    private fun modelWithResponder(
        documentsSupported: Boolean?,
        onCall: suspend (name: String, args: kotlinx.serialization.json.JsonObject) -> JsonElement,
    ): AppModel {
        PairingPreferences(app).saveAll(listOf(pairing))
        val snapshot =
            Snapshot(
                threads = emptyList(),
                items = emptyList(),
                queued = emptyList(),
                alerts = emptyMap(),
                capabilities = Capabilities(documents = documentsSupported),
            )
        val socket =
            object : WebSocketConnection {
                val incoming = Channel<String>(Channel.UNLIMITED)

                init {
                    incoming.trySend(
                        buildJsonObject {
                                put("type", "hosts")
                                putJsonArray("hosts") {
                                    add(
                                        buildJsonObject {
                                            put("id", hostId)
                                            put("name", "Studio Mac")
                                            put("protocol", 1)
                                            put("version", "1.0")
                                        }
                                    )
                                }
                            }
                            .toString()
                    )
                }

                override suspend fun send(text: String) {
                    val frame = RiverPilotJson.parseToJsonElement(text).jsonObject
                    if (frame["type"]?.jsonPrimitive?.content != "call") return
                    val id = frame["id"]?.jsonPrimitive?.long ?: return
                    val call = frame["call"]?.jsonPrimitive?.content ?: return
                    val args = frame["args"]?.jsonObject ?: buildJsonObject {}
                    val result =
                        when (call) {
                            "snapshot" ->
                                RiverPilotJson.parseToJsonElement(
                                    RiverPilotJson.encodeToString(snapshot)
                                )
                            else -> onCall(call, args)
                        }
                    incoming.trySend(
                        buildJsonObject {
                                put("type", "result")
                                put("host", hostId)
                                put("id", id)
                                put("result", result)
                            }
                            .toString()
                    )
                }

                override suspend fun receive(): String = incoming.receive()

                override suspend fun ping() = Unit

                override fun close() {
                    incoming.close()
                }

                override val keepsItselfAlive: Boolean
                    get() = true
            }
        val relay =
            RelayClient(
                url = "wss://fixture.invalid/client",
                opener = { socket },
                dispatcher = Dispatchers.Default,
            )
        return track(AppModel(app, relayClient = relay)).also { it.chooseOrderingHost(hostId) }
    }

    @Test
    fun emptyStateWaitsForHostAnswerBeforeShowingIllustratedEmptyForPlansAndBriefs() {
        val gate = CompletableDeferred<Unit>()
        val model =
            modelWithResponder(documentsSupported = true) { call, _ ->
                if (call == "plans") {
                    gate.await()
                    buildJsonObject {
                        putJsonArray("plans") {}
                        putJsonArray("threads") {}
                    }
                } else {
                    buildJsonObject { putJsonArray("briefs") {} }
                }
            }
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { RootScreen(model) } }

        settled { model.store.host(hostId)?.hasCurrentSnapshot == true }
        compose.onNodeWithTag("tab-Docs").performClick().assertIsSelected()
        compose.waitForIdle()

        // While the computer has not answered yet, show Loading and never flash "No plans yet".
        compose.onNodeWithTag("docs-loading").assertIsDisplayed()
        compose.onNodeWithTag("docs-empty").assertDoesNotExist()
        compose.onNodeWithText("No plans yet").assertDoesNotExist()

        // Once the computer answers empty, show the illustrated empty state for Plans and Briefs.
        gate.complete(Unit)
        settled { model.docs.state(hostId).loaded }
        compose.waitForIdle()
        compose.onNodeWithTag("docs-empty").assertIsDisplayed()
        compose.onNodeWithText("No plans yet").assertIsDisplayed()

        compose.onNodeWithTag("docs-briefs").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("docs-empty").assertIsDisplayed()
        compose.onNodeWithText("No briefs yet").assertIsDisplayed()
    }

    @Test
    fun olderDaemonWithoutDocumentsCapabilityShowsUpdateMessageWithoutRpc() {
        val docCalls = AtomicInteger()
        val model =
            modelWithResponder(documentsSupported = null) { call, _ ->
                if (call == "plans" || call == "read_brief") docCalls.incrementAndGet()
                buildJsonObject {}
            }
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { RootScreen(model) } }

        settled { model.store.host(hostId)?.hasCurrentSnapshot == true }
        compose.onNodeWithTag("tab-Docs").performClick().assertIsSelected()
        compose.waitForIdle()

        compose.onNodeWithTag("docs-unsupported").assertIsDisplayed()
        compose.onNodeWithText("Update your computer").assertIsDisplayed()
        assertEquals(0, docCalls.get())
    }

    @Test
    fun docsGridLazilyReadsAndCachesPreviewsAndOpensPlanAndBriefReaders() {
        val planReadCalls = AtomicInteger()
        val briefReadCalls = AtomicInteger()
        val model =
            modelWithResponder(documentsSupported = true) { call, args ->
                when (call) {
                    "plans" ->
                        buildJsonObject {
                            putJsonArray("plans") {
                                add(
                                    buildJsonObject {
                                        put("id", "plan-steps")
                                        put("kind", "plan")
                                        put("title", "Fix the loss spike")
                                        put("state", "active")
                                        put("revision", 2)
                                        put("threadId", "doc-thread")
                                        put("at", "2026-12-01T09:00:00.000Z")
                                        putJsonObject("tasks") {
                                            put("done", 1)
                                            put("total", 3)
                                        }
                                    }
                                )
                                add(
                                    buildJsonObject {
                                        put("id", "plan-trashed")
                                        put("kind", "plan")
                                        put("title", "Trashed plan")
                                        put("trashed", true)
                                    }
                                )
                            }
                            putJsonArray("threads") {
                                add(
                                    buildJsonObject {
                                        put("id", "doc-thread")
                                        put("title", "Fix loss spike")
                                    }
                                )
                            }
                        }
                    "plan" -> {
                        planReadCalls.incrementAndGet()
                        buildJsonObject {
                            put("id", "plan-steps")
                            put("title", "Fix the loss spike")
                            put("state", "active")
                            put("summary", "Locate the repeating shard.")
                            put("text", "Find the step, then the shard.")
                            putJsonArray("todos") {
                                add(
                                    buildJsonObject {
                                        put("id", "1")
                                        put("content", "Reproduce from the checkpoint")
                                        put("status", "completed")
                                    }
                                )
                                add(
                                    buildJsonObject {
                                        put("id", "2")
                                        put("content", "Lower the warmup")
                                        put("status", "in_progress")
                                    }
                                )
                                add(
                                    buildJsonObject {
                                        put("id", "3")
                                        put("content", "Dropped step")
                                        put("status", "cancelled")
                                    }
                                )
                            }
                        }
                    }
                    "read_brief" -> {
                        val id = args["id"]?.jsonPrimitive?.content
                        if (id == null) {
                            buildJsonObject {
                                putJsonArray("briefs") {
                                    add(
                                        buildJsonObject {
                                            put("id", "brief-text")
                                            put("title", "Why the loss spiked")
                                            put("summary", "One shard repeats.")
                                            put("revision", 1)
                                            put("threadId", "doc-thread")
                                            put("at", "2026-12-01T10:00:00.000Z")
                                        }
                                    )
                                }
                            }
                        } else {
                            briefReadCalls.incrementAndGet()
                            buildJsonObject {
                                put("id", "brief-text")
                                put("title", "Why the loss spiked")
                                put("summary", "One shard repeats.")
                                put("text", "The spike starts when **one shard** repeats.")
                            }
                        }
                    }
                    else -> buildJsonObject {}
                }
            }

        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { RootScreen(model) } }
        settled { model.store.host(hostId)?.hasCurrentSnapshot == true }

        // Open Docs tab -> Plans grid appears, trashed plan omitted, preview loaded lazily.
        compose.onNodeWithTag("tab-Docs").performClick().assertIsSelected()
        settled {
            model.docs.state(hostId).loaded && model.docs.state(hostId).previews.isNotEmpty()
        }
        compose.waitForIdle()

        compose.onNodeWithTag("plan-plan-steps").assertIsDisplayed()
        compose.onNodeWithTag("plan-plan-trashed").assertDoesNotExist()
        assertEquals(1, planReadCalls.get())
        assertEquals(0, briefReadCalls.get())

        // Tapping the plan card opens PlanDetailScreen; Back returns to the Docs grid.
        compose.onNodeWithTag("plan-plan-steps").performClick()
        compose.waitForIdle()
        assertEquals(AppRoute.Plan(hostId, "plan-steps"), model.currentRoute)
        settled {
            compose
                .onAllNodes(androidx.compose.ui.test.hasTestTag("plan-detail"))
                .fetchSemanticsNodes()
                .isNotEmpty()
        }
        compose.onNodeWithText("Locate the repeating shard.").assertIsDisplayed()
        compose.onNodeWithText("Reproduce from the checkpoint").assertIsDisplayed()
        compose.onNodeWithText("Find the step, then the shard.").assertIsDisplayed()

        compose.onNodeWithTag("doc-back").performClick()
        compose.waitForIdle()
        assertNull(model.currentRoute)
        assertEquals(AppTab.Docs, model.selectedTab)
        compose.onNodeWithTag("plan-plan-steps").assertIsDisplayed()

        // Switch to Briefs -> lazily reads brief preview and opens BriefDetailScreen.
        compose.onNodeWithTag("docs-briefs").performClick()
        settled { briefReadCalls.get() == 1 }
        compose.waitForIdle()
        compose.onNodeWithTag("brief-brief-text").assertIsDisplayed().performClick()
        compose.waitForIdle()
        assertEquals(AppRoute.Brief(hostId, "brief-text"), model.currentRoute)
        settled {
            compose
                .onAllNodes(androidx.compose.ui.test.hasTestTag("brief-detail"))
                .fetchSemanticsNodes()
                .isNotEmpty()
        }
        compose.onNodeWithText("One shard repeats.").assertIsDisplayed()
        compose.onNodeWithText("The spike starts when one shard repeats.").assertIsDisplayed()

        compose.onNodeWithTag("doc-back").performClick()
        compose.waitForIdle()
        assertNull(model.currentRoute)
        compose.onNodeWithTag("brief-brief-text").assertIsDisplayed()
    }

    @Test
    fun coldRestoredPlanReaderWaitsForSnapshotAndLoadsAutomatically() {
        val model =
            modelWithResponder(documentsSupported = true) { call, _ ->
                if (call == "plan") {
                    buildJsonObject {
                        put("id", "restored-plan")
                        put("title", "Restored Plan")
                        put("summary", "Loaded after snapshot arrived.")
                    }
                } else {
                    buildJsonObject {}
                }
            }
        // Push the plan route BEFORE store.start(), simulating cold process restoration.
        model.select(AppTab.Docs)
        model.openPlan(hostId, "restored-plan")

        compose.setContent { RiverPilotTheme { RootScreen(model) } }
        compose.waitForIdle()
        // Before snapshot arrives, no premature unsupported error is shown.
        compose.onNodeWithTag("doc-detail-error").assertDoesNotExist()

        // Once the store starts and snapshot arrives, the reader loads automatically.
        compose.runOnUiThread { model.store.start() }
        settled {
            compose
                .onAllNodes(androidx.compose.ui.test.hasTestTag("plan-detail"))
                .fetchSemanticsNodes()
                .isNotEmpty()
        }
        compose.onNodeWithText("Loaded after snapshot arrived.").assertIsDisplayed()
    }

    @Test
    fun desktopInitiatedRevocationClearsDocsCache() {
        PairingPreferences(app).saveAll(listOf(pairing))
        val firstDrop = CompletableDeferred<Unit>()
        var attempts = 0
        val snapshot =
            Snapshot(
                threads = emptyList(),
                items = emptyList(),
                queued = emptyList(),
                alerts = emptyMap(),
                capabilities = Capabilities(documents = true),
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = {
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission {
                                val current = ++attempts
                                if (current > 1) {
                                    throw DirectRefusal(Direct.CLOSE_NOT_PAIRED, "", "revoked")
                                }
                                val socket =
                                    object : WebSocketConnection {
                                        val incoming = Channel<String>(Channel.UNLIMITED)

                                        init {
                                            incoming.trySend(
                                                buildJsonObject {
                                                        put("type", "hosts")
                                                        putJsonArray("hosts") {
                                                            add(
                                                                buildJsonObject {
                                                                    put("id", hostId)
                                                                    put("name", "Studio Mac")
                                                                    put("protocol", 1)
                                                                    put("version", "1.0")
                                                                }
                                                            )
                                                        }
                                                    }
                                                    .toString()
                                            )
                                        }

                                        override suspend fun send(text: String) {
                                            val frame =
                                                RiverPilotJson.parseToJsonElement(text).jsonObject
                                            if (frame["type"]?.jsonPrimitive?.content != "call")
                                                return
                                            val id = frame["id"]?.jsonPrimitive?.long ?: return
                                            val call =
                                                frame["call"]?.jsonPrimitive?.content ?: return
                                            val result =
                                                when (call) {
                                                    "snapshot" ->
                                                        RiverPilotJson.parseToJsonElement(
                                                            RiverPilotJson.encodeToString(snapshot)
                                                        )
                                                    "plans" ->
                                                        buildJsonObject {
                                                            putJsonArray("plans") {
                                                                add(
                                                                    buildJsonObject {
                                                                        put("id", "secret-plan")
                                                                        put("kind", "plan")
                                                                        put("title", "Private Plan")
                                                                    }
                                                                )
                                                            }
                                                            putJsonArray("threads") {}
                                                        }
                                                    "read_brief" ->
                                                        buildJsonObject {
                                                            putJsonArray("briefs") {}
                                                        }
                                                    else -> buildJsonObject {}
                                                }
                                            incoming.trySend(
                                                buildJsonObject {
                                                        put("type", "result")
                                                        put("host", hostId)
                                                        put("id", id)
                                                        put("result", result)
                                                    }
                                                    .toString()
                                            )
                                        }

                                        override suspend fun receive(): String {
                                            val next = incoming.tryReceive().getOrNull()
                                            if (next != null) return next
                                            if (firstDrop.isCompleted) throw IOException("dropped")
                                            return try {
                                                incoming.receive()
                                            } catch (_: Exception) {
                                                throw IOException("closed")
                                            }
                                        }

                                        override suspend fun ping() = Unit

                                        override fun close() {
                                            incoming.close()
                                        }

                                        override val keepsItselfAlive: Boolean = true
                                    }
                                firstDrop.invokeOnCompletion { socket.close() }
                                return Admission(socket, pairing)
                            }
                        }
                    },
                    timing = fastRelayTiming,
                )
            )
        model.chooseOrderingHost(hostId)
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { RootScreen(model) } }
        settled { model.store.host(hostId)?.hasCurrentSnapshot == true }

        compose.onNodeWithTag("tab-Docs").performClick()
        settled { model.docs.state(hostId).plans.any { it.id == "secret-plan" } }

        // Simulate desktop-initiated disconnection (drop socket -> reconnect returns 4001 revoked).
        firstDrop.complete(Unit)
        settled { model.pairings.isEmpty() }
        assertEquals(false, model.docs.state(hostId).loaded)
        assertEquals(emptyList<String>(), model.docs.state(hostId).plans.map { it.id })
    }
}
