package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.DirectPairOffer
import ai.river.pilot.PairingPreferences
import ai.river.pilot.kit.Admission
import ai.river.pilot.kit.Capabilities
import ai.river.pilot.kit.DirectPairing
import ai.river.pilot.kit.DirectRoute
import ai.river.pilot.kit.IrohOffer
import ai.river.pilot.kit.Lookup
import ai.river.pilot.kit.PairingClaim
import ai.river.pilot.kit.PairingLink
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RelayError
import ai.river.pilot.kit.RelayRequest
import ai.river.pilot.kit.RelayTiming
import ai.river.pilot.kit.RiverPilotAddress
import ai.river.pilot.kit.RiverPilotJson
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.ThreadGrouping
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.ThreadTriage
import ai.river.pilot.kit.WebSocketConnection
import ai.river.pilot.kit.base64Url
import android.app.Application
import android.content.Context
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class ConnectDirectlyTest {
    @get:Rule val compose = createComposeRule()
    private val models = mutableListOf<AppModel>()
    private val app
        get() = RuntimeEnvironment.getApplication() as Application

    private val epHub =
        RiverPilotAddress.Iroh(
            "a".repeat(64),
            listOf("https://relay.example/"),
            Lookup.Public,
            listOf("192.0.2.1:7842"),
        )
    private val epPeer =
        RiverPilotAddress.Iroh(
            "b".repeat(64),
            listOf("https://relay.example/"),
            Lookup.Public,
            listOf("192.0.2.2:7842"),
        )
    private val hubId = "host-hub"
    private val peerId = "host-peer"
    private val hubPairing = DirectPairing(null, epHub, hubId, "Hub Desktop", "dev-hub")
    private val peerPairing = DirectPairing(null, epPeer, peerId, "Build VM", "dev-peer")
    private val secretCode = ByteArray(32) { 9 }.base64Url()
    private val validPeerLinkText = "river-pilot://pair?v=2&code=$secretCode&host=$peerId"
    private val validPeerLink = PairingLink(epPeer, secretCode, peerId, "Build VM")

    @After
    fun tearDown() {
        runBlocking { for (model in models) model.close() }
        models.clear()
    }

    private fun track(model: AppModel): AppModel = model.also { models.add(it) }

    private fun settled(check: () -> Boolean) =
        compose.waitUntil(10_000) {
            ShadowLooper.idleMainLooper()
            check()
        }

    private class ScriptedConnection(
        advertisedHosts: List<Pair<String, String>>,
        private val snapshots: Map<String, Snapshot>,
        private val onDirectPair:
            (suspend (host: String, id: Long, args: JsonElement?) -> String?)? =
            null,
    ) : WebSocketConnection {
        val incoming = Channel<String>(Channel.UNLIMITED)
        val directPairCalls = mutableListOf<Pair<String, JsonElement?>>()
        val snapshotCalls = mutableListOf<String>()
        @Volatile var closed = false
        override val keepsItselfAlive: Boolean = true

        init {
            val frame = buildJsonObject {
                put("type", "hosts")
                putJsonArray("hosts") {
                    for ((id, name) in advertisedHosts) {
                        add(
                            buildJsonObject {
                                put("id", id)
                                put("name", name)
                                put("protocol", 1)
                                put("version", "1.0")
                            }
                        )
                    }
                }
            }
            incoming.trySend(frame.toString())
        }

        override suspend fun send(text: String) {
            val obj = RiverPilotJson.parseToJsonElement(text).jsonObject
            val host = obj["host"]?.jsonPrimitive?.content ?: return
            val id = obj["id"]?.jsonPrimitive?.long ?: return
            val call = obj["call"]?.jsonPrimitive?.content ?: return
            when (call) {
                "snapshot" -> {
                    synchronized(snapshotCalls) { snapshotCalls.add(host) }
                    val snap =
                        snapshots[host]
                            ?: Snapshot(emptyList(), emptyList(), emptyList(), emptyMap())
                    val reply = buildJsonObject {
                        put("type", "result")
                        put("host", host)
                        put("id", id)
                        put(
                            "result",
                            RiverPilotJson.parseToJsonElement(RiverPilotJson.encodeToString(snap)),
                        )
                    }
                    incoming.trySend(reply.toString())
                }
                "direct_pair" -> {
                    val args = obj["args"]
                    synchronized(directPairCalls) { directPairCalls.add(host to args) }
                    onDirectPair?.invoke(host, id, args)?.let { incoming.trySend(it) }
                }
                else -> {
                    val reply = buildJsonObject {
                        put("type", "result")
                        put("host", host)
                        put("id", id)
                        put("result", buildJsonObject { put("ok", true) })
                    }
                    incoming.trySend(reply.toString())
                }
            }
        }

        override suspend fun receive(): String =
            incoming.receiveCatching().getOrNull() ?: throw IOException("closed")

        override suspend fun ping() = Unit

        override fun close() {
            closed = true
            incoming.close()
        }
    }

    private fun directPairResult(host: String, id: Long, replyHost: String, link: String): String =
        buildJsonObject {
                put("type", "result")
                put("host", host)
                put("id", id)
                put(
                    "result",
                    buildJsonObject {
                        put("link", link)
                        put("host", replyHost)
                        put("name", "Build VM")
                        put("expiresAt", 4_102_444_800L)
                    },
                )
            }
            .toString()

    private fun directPairError(host: String, id: Long, message: String): String =
        buildJsonObject {
                put("type", "error")
                put("host", host)
                put("id", id)
                put("error", message)
            }
            .toString()

    private fun snap(directPair: Boolean?): Snapshot =
        Snapshot(
            threads = emptyList(),
            items = emptyList(),
            queued = emptyList(),
            alerts = emptyMap(),
            capabilities = Capabilities(directPair = directPair),
        )

    @Test
    fun happyPathTapConnectDirectlyPromotesToDirectAndSavesStandardPairing() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val gateRpc = CompletableDeferred<Unit>()
        val gateDial = CompletableDeferred<Admission>()
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    gateRpc.await()
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val peerConn =
            ScriptedConnection(
                advertisedHosts = listOf(peerId to "Build VM"),
                snapshots = mapOf(peerId to snap(null)),
            )

        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer ->
                                        if (claim != null) gateDial.await()
                                        else Admission(peerConn, peerPairing)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { text ->
                        assertEquals(validPeerLinkText, text)
                        validPeerLink
                    },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }

        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }
        compose.runOnIdle { model.chooseOrderingHost(peerId) }
        val completionsBefore = model.pairingCompletions
        compose.waitForIdle()

        // Proxied peer shows explanation and "Connect directly"; hub does not.
        compose
            .onNodeWithText(
                "Pairs this phone directly with this computer so it works even when your desktop is off."
            )
            .assertIsDisplayed()
        compose.onNodeWithTag("connect-directly-$peerId").assertIsDisplayed()
        compose.onNodeWithTag("connect-directly-$hubId").assertDoesNotExist()

        // Tap "Connect directly": shows inline progress and disables duplicate taps.
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == peerId }
        compose.waitForIdle()
        compose.onNodeWithText("Connecting…").assertIsDisplayed()
        compose.onNodeWithTag("connect-directly-$peerId").assertIsNotEnabled()
        assertEquals(AppModel.PairingState.Idle, model.pairingState)

        // Duplicate programmatic call while busy is ignored.
        compose.runOnIdle { model.connectDirectly(peerId) }

        // Complete RPC and direct Iroh admission.
        gateRpc.complete(Unit)
        gateDial.complete(Admission(peerConn, peerPairing))

        settled { model.isDirectlyPaired(peerId) && model.directPairingHost == null }
        settled { synchronized(peerConn.snapshotCalls) { peerId in peerConn.snapshotCalls } }
        compose.waitForIdle()

        // Exactly one direct_pair RPC with args: {}.
        val calls = synchronized(hubConn.directPairCalls) { hubConn.directPairCalls.toList() }
        assertEquals(listOf(peerId to JsonObject(emptyMap())), calls)

        // Standard DirectPairing persisted with zero new required fields.
        assertEquals(listOf(hubPairing, peerPairing), model.pairings)
        assertEquals(listOf(hubPairing, peerPairing), PairingPreferences(app).loadAll())
        val rawSaved =
            app.getSharedPreferences("river-pilot-direct", Context.MODE_PRIVATE)
                .getString("pairings", null)
        val savedPeerJson =
            RiverPilotJson.parseToJsonElement(checkNotNull(rawSaved))
                .jsonArray
                .map { it.jsonObject }
                .first { it["hostId"]?.jsonPrimitive?.content == peerId }
        assertEquals(setOf("iroh", "irohFirst", "hostId", "hostName", "device"), savedPeerJson.keys)
        assertEquals(peerPairing, DirectPairing.from(savedPeerJson))

        // Action disappears once directly paired; preserves orderingHost and QR pairing state.
        compose.onNodeWithTag("connect-directly-$peerId").assertDoesNotExist()
        compose.onNodeWithTag("forget-computer-$peerId").assertIsDisplayed()
        assertEquals(peerId, model.orderingHost)
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertEquals(completionsBefore, model.pairingCompletions)
        assertNull(model.directPairErrors[peerId])
        assertNull(model.store.error.value)
        assertNull(model.notice)
        assertFalse(hubConn.closed)
        assertFalse(peerConn.closed)

        // Closing the desktop hub leaves the newly direct-paired computer online independently.
        hubConn.close()
        settled { model.store.host(hubId)?.online == false }
        assertTrue(model.store.host(peerId)?.online == true)
        assertFalse(peerConn.closed)
    }

    @Test
    fun capabilityGatingHidesActionWhenFalseOmittedOrDirectlyPaired() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val hubConn =
            ScriptedConnection(
                advertisedHosts =
                    listOf(
                        hubId to "Hub Desktop",
                        "host-false" to "Disabled VM",
                        "host-omitted" to "Legacy VM",
                        "host-true" to "Capable VM",
                    ),
                snapshots =
                    mapOf(
                        hubId to snap(true),
                        "host-false" to snap(false),
                        "host-omitted" to snap(null),
                        "host-true" to snap(true),
                    ),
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
                            ): Admission = Admission(hubConn, hubPairing)
                        }
                    },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }

        settled { model.store.hosts.value.count { it.online && it.snapshot != null } == 4 }
        compose.waitForIdle()

        compose.onNodeWithTag("connect-directly-$hubId").assertDoesNotExist()
        compose.onNodeWithTag("connect-directly-host-false").assertDoesNotExist()
        compose.onNodeWithTag("connect-directly-host-omitted").assertDoesNotExist()
        compose.onNodeWithTag("connect-directly-host-true").assertIsDisplayed()
    }

    @Test
    fun rejectsReplyHostMismatchParsedHostMismatchAndNonIrohLinkBeforeDialing() {
        // Verify DirectPairOffer redacts link in toString().
        val offerString = DirectPairOffer(validPeerLinkText, peerId).toString()
        assertFalse(offerString.contains(secretCode))
        assertFalse(offerString.contains("river-pilot://"))

        PairingPreferences(app).saveAll(listOf(hubPairing))
        val peerDials = AtomicInteger(0)
        var nextReplyHost = "host-other"
        var nextParsedLink = validPeerLink
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = nextReplyHost, link = validPeerLinkText)
                },
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    else -> {
                                        peerDials.incrementAndGet()
                                        error("must never dial mismatched or non-Iroh link")
                                    }
                                }
                        }
                    },
                    parseLink = { nextParsedLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }

        // (a) reply.host != targetHostId rejected before dialing.
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        assertEquals(0, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertFalse(model.directPairErrors[peerId]!!.contains(secretCode))
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)
        compose.onNodeWithTag("connect-directly-error-$peerId").assertIsDisplayed()

        // (b) reply.host == target, but parsed.host != target rejected BEFORE dialing.
        nextReplyHost = peerId
        nextParsedLink = PairingLink(epPeer, secretCode, "host-spoofed", "Spoofed VM")
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        assertEquals(0, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertFalse(model.directPairErrors[peerId]!!.contains(secretCode))
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)

        // (c) Non-Iroh (v=1 pinned wss://) link rejected BEFORE dialing.
        nextParsedLink =
            PairingLink(
                RiverPilotAddress.Pinned("wss://192.0.2.9:7842/client", ByteArray(32) { 3 }),
                secretCode,
                peerId,
                "Build VM",
            )
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        assertEquals(0, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)

        // (d) Iroh endpoint colliding with an already-paired computer rejected BEFORE dialing.
        nextParsedLink = PairingLink(epHub, secretCode, peerId, "Build VM")
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        assertEquals(0, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)

        // Hub proxy stays alive and serving the proxied host.
        assertFalse(hubConn.closed)
        assertTrue(model.store.host(peerId)?.online == true)
    }

    @Test
    fun rejectsWelcomeHostIdMismatchBeforeSavingAndKeepsHubProxyIntact() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val peerDials = AtomicInteger(0)
        // Malicious peer tries to impersonate the hub itself (host-hub) to clobber the hub slot.
        val spoofedConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Evil Hub"),
                snapshots = mapOf(hubId to snap(null)),
            )
        val spoofedPairing = DirectPairing(null, epPeer, hubId, "Evil Hub", "dev-evil")
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> {
                                        peerDials.incrementAndGet()
                                        Admission(spoofedConn, spoofedPairing)
                                    }
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }

        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        compose.waitForIdle()

        assertTrue(spoofedConn.closed)
        assertEquals(1, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertEquals(listOf(hubPairing), PairingPreferences(app).loadAll())
        assertFalse(model.isDirectlyPaired(peerId))
        assertFalse(hubConn.closed)
        assertTrue(model.store.host(peerId)?.online == true)
        assertNull(model.store.error.value)
        assertNull(model.notice)
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        compose.onNodeWithTag("connect-directly-error-$peerId").assertIsDisplayed()
    }

    @Test
    fun rejectsUnexpectedAwaitingApprovalCancelsDialAndKeepsHubProxy() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val dialCancelled = AtomicBoolean(false)
        val peerDials = AtomicInteger(0)
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> {
                                        peerDials.incrementAndGet()
                                        confirm("654321")
                                        try {
                                            awaitCancellation()
                                        } catch (e: CancellationException) {
                                            dialCancelled.set(true)
                                            throw e
                                        }
                                    }
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }

        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled {
            dialCancelled.get() &&
                model.directPairingHost == null &&
                model.directPairErrors[peerId] != null
        }

        assertEquals(1, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)
        assertFalse(hubConn.closed)
        assertTrue(model.store.host(peerId)?.online == true)
    }

    @Test
    fun directPairRpcErrorAndTimeoutKeepProxyWithoutStoreErrorOrRetries() {
        val hubWss = RiverPilotAddress.Pinned("wss://hub.example:7842/client", ByteArray(32) { 1 })
        val hubWssPairing = DirectPairing(hubWss, null, hubId, "Hub Desktop", "dev-hub")
        val hubMovedPairing = DirectPairing(hubWss, epHub, hubId, "Hub Desktop", "dev-hub")
        PairingPreferences(app).saveAll(listOf(hubWssPairing))
        val peerDials = AtomicInteger(0)
        val timeoutRpcSent = CompletableDeferred<Unit>()
        val replacementReady = CompletableDeferred<Unit>()
        val hubIrohAdmitted = AtomicBoolean(false)
        var mode = "error"
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    when (mode) {
                        "error" -> directPairError(host, id, "Phones are turned off on Build VM")
                        "timeout" -> {
                            timeoutRpcSent.complete(Unit)
                            null
                        }
                        else ->
                            directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                    }
                },
            )
        val hubConn2 =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
            )
        val fastTimeoutTiming =
            RelayTiming(
                connectTimeout = 300,
                firstBackoff = 20,
                maxBackoff = 50,
                pingEvery = 60_000,
                pongTimeout = 10_000,
                stableConnection = 60_000,
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    hubWss ->
                                        Admission(hubConn, hubWssPairing, IrohOffer.Offered(epHub))
                                    epHub -> {
                                        replacementReady.await()
                                        hubIrohAdmitted.set(true)
                                        Admission(hubConn2, hubMovedPairing)
                                    }
                                    else -> {
                                        peerDials.incrementAndGet()
                                        error("must not dial on RPC error/timeout")
                                    }
                                }
                        }
                    },
                    timing = fastTimeoutTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }

        // (a) RPC error (e.g. phones off / revoked) shows inline error, never store.error, zero
        // retries.
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        compose.waitForIdle()

        assertEquals("Phones are turned off on Build VM", model.directPairErrors[peerId])
        compose.onNodeWithTag("connect-directly-error-$peerId").assertIsDisplayed()
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.store.error.value)
        assertNull(model.notice)
        assertEquals(0, peerDials.get())
        assertEquals(1, synchronized(hubConn.directPairCalls) { hubConn.directPairCalls.size })
        assertFalse(hubConn.closed)
        assertTrue(model.store.host(peerId)?.online == true)

        // (b) RPC timeout cleans up pending WITHOUT a late reply so a ready transport replacement
        // (wss:// -> Iroh move) completes via swapIfIdle(), shows inline error, and leaves
        // store.error / QR state clean.
        mode = "timeout"
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { timeoutRpcSent.isCompleted && model.directPairingHost == peerId }
        replacementReady.complete(Unit)
        settled { hubIrohAdmitted.get() }
        assertFalse(hubConn.closed)
        ShadowLooper.idleMainLooper(350, TimeUnit.MILLISECONDS)
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        settled { hubConn.closed && model.pairings.single().irohFirst }
        settled { model.store.host(peerId)?.online == true }
        assertNotNull(model.directPairErrors[peerId])
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)
        assertEquals(0, peerDials.get())
        assertEquals(2, synchronized(hubConn.directPairCalls) { hubConn.directPairCalls.size })
        assertFalse(hubConn2.closed)
    }

    @Test
    fun dialFailureShowsInlineErrorWithoutMutatingQrPairingNoticeOrStoreError() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val peerDials = AtomicInteger(0)
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> {
                                        peerDials.incrementAndGet()
                                        throw RelayError.NoPath("no direct route")
                                    }
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }

        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        compose.waitForIdle()

        assertEquals(1, peerDials.get())
        assertEquals(listOf(hubPairing), model.pairings)
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)
        assertFalse(hubConn.closed)
        assertTrue(model.store.host(peerId)?.online == true)
        compose.onNodeWithTag("connect-directly-error-$peerId").assertIsDisplayed()
    }

    @Test
    fun refusesConnectDirectlyWhileManualQrPairingActiveAndClearsErrorOnQrPairAndForget() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val allowQr = CompletableDeferred<Admission>()
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairError(host, id, "Direct pair temporarily unavailable")
                },
            )
        val peerConn =
            ScriptedConnection(
                advertisedHosts = listOf(peerId to "Build VM"),
                snapshots = mapOf(peerId to snap(null)),
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> {
                                        if (claim != null) {
                                            confirm("777888")
                                            allowQr.await()
                                        } else {
                                            Admission(peerConn, peerPairing)
                                        }
                                    }
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }

        // First trigger a direct-pair error on peerId.
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { model.directPairingHost == null && model.directPairErrors[peerId] != null }
        assertEquals(1, synchronized(hubConn.directPairCalls) { hubConn.directPairCalls.size })

        // Start a manual QR pairing attempt: connectDirectly must be disabled and refused without
        // cancelling the active QR attempt.
        compose.runOnIdle { model.pair(validPeerLink) }
        settled { (model.pairingState as? AppModel.PairingState.Pairing)?.digits == "777888" }
        compose.waitForIdle()
        compose.onNodeWithTag("connect-directly-$peerId").assertIsNotEnabled()

        compose.runOnIdle { model.connectDirectly(peerId) }
        compose.waitForIdle()
        assertNull(model.directPairingHost)
        assertEquals(1, synchronized(hubConn.directPairCalls) { hubConn.directPairCalls.size })
        assertEquals(AppModel.PairingState.Pairing("Build VM", "777888"), model.pairingState)

        // Completing the manual QR pairing clears the prior directPairError for peerId.
        allowQr.complete(Admission(peerConn, peerPairing))
        settled {
            model.isDirectlyPaired(peerId) && model.pairingState == AppModel.PairingState.Idle
        }
        assertNull(model.directPairErrors[peerId])

        // Forgetting a computer also clears any directPairError entry for it.
        compose.runOnIdle {
            model.directPairErrors[peerId] = "stale error"
            model.forget(peerId)
        }
        settled { !model.isDirectlyPaired(peerId) }
        assertNull(model.directPairErrors[peerId])
    }

    @Test
    fun delayedDirectPairRpcAfterBackgroundedDoesNotCancelBackgroundPause() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        val hubConnections = mutableListOf<ScriptedConnection>()
        val rpcRequestId = CompletableDeferred<Long>()
        val dialStarted = CompletableDeferred<Unit>()
        val dialCancelled = AtomicBoolean(false)
        val peerDials = AtomicInteger(0)
        var hubMode = "hold"
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> {
                                        val conn =
                                            ScriptedConnection(
                                                advertisedHosts =
                                                    listOf(
                                                        hubId to "Hub Desktop",
                                                        peerId to "Build VM",
                                                    ),
                                                snapshots =
                                                    mapOf(
                                                        hubId to snap(null),
                                                        peerId to snap(true),
                                                    ),
                                                onDirectPair = { host, id, _ ->
                                                    if (hubMode == "hold") {
                                                        rpcRequestId.complete(id)
                                                        null
                                                    } else {
                                                        directPairResult(
                                                            host,
                                                            id,
                                                            replyHost = peerId,
                                                            link = validPeerLinkText,
                                                        )
                                                    }
                                                },
                                            )
                                        synchronized(hubConnections) { hubConnections.add(conn) }
                                        Admission(conn, hubPairing)
                                    }
                                    epPeer -> {
                                        peerDials.incrementAndGet()
                                        dialStarted.complete(Unit)
                                        try {
                                            awaitCancellation()
                                        } catch (e: CancellationException) {
                                            dialCancelled.set(true)
                                            throw e
                                        }
                                    }
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    backgroundPauseDelayMillis = 100L,
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        compose.setContent { RiverPilotTheme { SettingsScreen(model, onDone = {}) } }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }
        val firstHub = synchronized(hubConnections) { hubConnections.single() }

        // (a) Background while direct_pair RPC is pending, then deliver a delayed reply before the
        // grace window expires: must never dial or cancel pauseJob, and pause must still fire.
        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { rpcRequestId.isCompleted && model.directPairingHost == peerId }
        val pendingId = runBlocking { rpcRequestId.await() }

        compose.runOnUiThread { model.backgrounded() }
        assertNull(model.directPairingHost)
        assertFalse(firstHub.closed)

        firstHub.incoming.trySend(
            directPairResult(peerId, pendingId, replyHost = peerId, link = validPeerLinkText)
        )
        ShadowLooper.idleMainLooper(150, TimeUnit.MILLISECONDS)
        settled { firstHub.closed }
        assertEquals(0, peerDials.get())
        assertFalse(model.isDirectlyPaired(peerId))
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)
        assertNull(model.directPairErrors[peerId])

        // (b) Foreground, resume, enter the direct-pair dial phase, then background: cancels the
        // direct-pair dial and still pauses the hub connection after the grace window.
        hubMode = "reply"
        compose.runOnUiThread { model.foregrounded() }
        settled {
            synchronized(hubConnections) { hubConnections.size >= 2 } &&
                model.store.host(peerId)?.snapshot?.capabilities?.directPair == true
        }
        val secondHub = synchronized(hubConnections) { hubConnections.last() }

        compose.onNodeWithTag("connect-directly-$peerId").performClick()
        settled { dialStarted.isCompleted && model.directPairingHost == peerId }
        compose.runOnUiThread { model.backgrounded() }
        ShadowLooper.idleMainLooper(150, TimeUnit.MILLISECONDS)
        settled { dialCancelled.get() && secondHub.closed }
        assertNull(model.directPairingHost)
        assertEquals(1, peerDials.get())
        assertFalse(model.isDirectlyPaired(peerId))
        assertEquals(AppModel.PairingState.Idle, model.pairingState)
        assertNull(model.notice)
        assertNull(model.store.error.value)
    }

    @Test
    fun directUpgradeFromSingleHubSwitchesDefaultOrderingToAllComputersAndSurvivesHubOffline() {
        // 1. Single paired hub with default orderingHost == hubId: upgrading linked VM switches to
        // ALL_HOSTS so closing the hub keeps header, sidebar, and New Message working on the VM.
        PairingPreferences(app).saveAll(listOf(hubPairing))
        app.getSharedPreferences("river-pilot", Context.MODE_PRIVATE)
            .edit()
            .putString("sidebarOrderingHost", hubId)
            .commit()
        val vmThread =
            RiverPilotThread(
                id = "t-vm-live",
                title = "VM task created while laptop closed",
                cwd = "/vm",
                model = "m",
                placement = Placement.Active,
                position = 0,
                status = ThreadStatus.Idle,
                unread = false,
            )
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val peerConn =
            ScriptedConnection(
                advertisedHosts = listOf(peerId to "Build VM"),
                snapshots =
                    mapOf(
                        peerId to
                            Snapshot(
                                threads = listOf(vmThread),
                                items = emptyList(),
                                queued = emptyList(),
                                alerts = emptyMap(),
                                capabilities = Capabilities(newThreads = true),
                            )
                    ),
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> Admission(peerConn, peerPairing)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }
        assertEquals(hubId, model.orderingHost)

        compose.runOnUiThread { model.connectDirectly(peerId) }
        settled { model.isDirectlyPaired(peerId) && model.directPairingHost == null }
        settled { model.store.host(peerId)?.thread("t-vm-live") != null }

        assertEquals(ThreadGrouping.ALL_HOSTS, model.orderingHost)
        assertEquals(
            ThreadGrouping.ALL_HOSTS,
            app.getSharedPreferences("river-pilot", Context.MODE_PRIVATE)
                .getString("sidebarOrderingHost", null),
        )

        // Hub closes: root header tracks All computers (null), VM thread stays visible in unified
        // sections, and unifiedOrderingHost resolves to online Build VM.
        hubConn.close()
        settled { model.store.host(hubId)?.online == false }
        val hosts = model.store.hosts.value
        assertNull(resolveRootHostId(model.orderingHost, hosts, model.pairings))
        assertEquals(peerId, model.unifiedOrderingHost(hosts))
        val sections =
            ThreadTriage.sections(
                hosts,
                null,
                Placement.Active,
                model.unifiedOrderingHost(hosts),
                model.pairings.associate { it.hostId to it.hostName },
            )
        assertTrue(sections.flatMap { it.rows }.any { it.thread.id == "t-vm-live" })
    }

    @Test
    fun directUpgradeFromMultiplePairingsPreservesExplicitHubFilter() {
        val epThird =
            RiverPilotAddress.Iroh(
                "c".repeat(64),
                listOf("https://relay.example/"),
                Lookup.Public,
                listOf("192.0.2.3:7842"),
            )
        val thirdId = "host-third"
        val thirdPairing = DirectPairing(null, epThird, thirdId, "Second Mac", "dev-third")
        PairingPreferences(app).saveAll(listOf(hubPairing, thirdPairing))
        app.getSharedPreferences("river-pilot", Context.MODE_PRIVATE)
            .edit()
            .putString("sidebarOrderingHost", hubId)
            .commit()
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val thirdConn =
            ScriptedConnection(
                advertisedHosts = listOf(thirdId to "Second Mac"),
                snapshots = mapOf(thirdId to snap(null)),
            )
        val peerConn =
            ScriptedConnection(
                advertisedHosts = listOf(peerId to "Build VM"),
                snapshots = mapOf(peerId to snap(null)),
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epThird -> Admission(thirdConn, thirdPairing)
                                    epPeer -> Admission(peerConn, peerPairing)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }
        assertEquals(hubId, model.orderingHost)

        compose.runOnUiThread { model.connectDirectly(peerId) }
        settled { model.isDirectlyPaired(peerId) && model.directPairingHost == null }
        assertEquals(hubId, model.orderingHost)
    }

    @Test
    fun directUpgradeFromSingleHubPreservesOtherProxiedHostFilter() {
        val otherId = "host-other"
        PairingPreferences(app).saveAll(listOf(hubPairing))
        app.getSharedPreferences("river-pilot", Context.MODE_PRIVATE)
            .edit()
            .putString("sidebarOrderingHost", otherId)
            .commit()
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM", otherId to "Other VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true), otherId to snap(null)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val peerConn =
            ScriptedConnection(
                advertisedHosts = listOf(peerId to "Build VM"),
                snapshots = mapOf(peerId to snap(null)),
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> Admission(peerConn, peerPairing)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        settled {
            model.store.host(peerId)?.snapshot?.capabilities?.directPair == true &&
                model.store.host(otherId) != null
        }
        assertEquals(otherId, model.orderingHost)

        compose.runOnUiThread { model.connectDirectly(peerId) }
        settled { model.isDirectlyPaired(peerId) && model.directPairingHost == null }
        assertEquals(otherId, model.orderingHost)
    }

    @Test
    fun directUpgradeFromSingleHubSwitchesEmptyOrderingToAllComputers() {
        PairingPreferences(app).saveAll(listOf(hubPairing))
        app.getSharedPreferences("river-pilot", Context.MODE_PRIVATE)
            .edit()
            .remove("sidebarOrderingHost")
            .commit()
        val hubConn =
            ScriptedConnection(
                advertisedHosts = listOf(hubId to "Hub Desktop", peerId to "Build VM"),
                snapshots = mapOf(hubId to snap(null), peerId to snap(true)),
                onDirectPair = { host, id, _ ->
                    directPairResult(host, id, replyHost = peerId, link = validPeerLinkText)
                },
            )
        val peerConn =
            ScriptedConnection(
                advertisedHosts = listOf(peerId to "Build VM"),
                snapshots = mapOf(peerId to snap(null)),
            )
        val model =
            track(
                AppModel(
                    app,
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epHub -> Admission(hubConn, hubPairing)
                                    epPeer -> Admission(peerConn, peerPairing)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    parseLink = { validPeerLink },
                    timing = fastRelayTiming,
                )
            )
        compose.runOnUiThread { model.store.start() }
        settled { model.store.host(peerId)?.snapshot?.capabilities?.directPair == true }
        assertEquals("", model.orderingHost)

        compose.runOnUiThread { model.connectDirectly(peerId) }
        settled { model.isDirectlyPaired(peerId) && model.directPairingHost == null }
        assertEquals(ThreadGrouping.ALL_HOSTS, model.orderingHost)
    }
}
