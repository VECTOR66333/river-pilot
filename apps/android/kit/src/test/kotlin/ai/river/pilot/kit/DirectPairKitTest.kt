package ai.river.pilot.kit

import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long

class DirectPairKitTest {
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
    private val hubPairing = DirectPairing(null, epHub, "host-hub", "Hub Desktop", "dev-hub")
    private val peerPairing = DirectPairing(null, epPeer, "host-peer", "Build VM", "dev-peer")
    private val peerLink =
        PairingLink(epPeer, ByteArray(32) { 7 }.base64Url(), "host-peer", "Build VM")

    private class FakeConn(
        private val replacementReady: CompletableDeferred<Unit>? = null,
        private val onReplacementAliveCheck: ((waited: Boolean) -> Unit)? = null,
        private val onCall:
            ((host: String, id: Long, name: String, args: JsonElement?) -> String?)? =
            null,
    ) : WebSocketConnection {
        val incoming = Channel<String>(Channel.UNLIMITED)
        val calls = mutableListOf<Triple<String, String, JsonElement?>>()
        @Volatile var closed = false
        override val keepsItselfAlive: Boolean = true

        override suspend fun replacement() {
            replacementReady?.await() ?: awaitCancellation()
        }

        override fun replacementAlive(waited: Boolean): Boolean {
            onReplacementAliveCheck?.invoke(waited)
            return true
        }

        override suspend fun send(text: String) {
            val obj = RiverPilotJson.parseToJsonElement(text).jsonObject
            val host = obj["host"]?.jsonPrimitive?.content ?: return
            val id = obj["id"]?.jsonPrimitive?.long ?: return
            val call = obj["call"]?.jsonPrimitive?.content ?: return
            val args = obj["args"]
            synchronized(calls) { calls.add(Triple(host, call, args)) }
            onCall?.invoke(host, id, call, args)?.let { incoming.trySend(it) }
        }

        override suspend fun receive(): String =
            incoming.receiveCatching().getOrNull() ?: throw IOException("socket closed")

        override suspend fun ping() = Unit

        override fun close() {
            closed = true
            incoming.close()
        }
    }

    private fun hostsFrame(vararg hosts: Pair<String, String>): String {
        val items =
            hosts.joinToString(",") { (id, name) ->
                """{"id":"$id","name":"$name","protocol":1,"version":"1.0"}"""
            }
        return """{"type":"hosts","hosts":[$items]}"""
    }

    private fun fastTiming(connectTimeout: Long = 2_000) =
        RelayTiming(
            connectTimeout = connectTimeout,
            firstBackoff = 20,
            maxBackoff = 50,
            pingEvery = 60_000,
            pongTimeout = 10_000,
            stableConnection = 60_000,
        )

    @Test
    fun capabilitiesDecodesDirectPairTrueFalseAndOmitted() {
        val enabled =
            RiverPilotJson.decodeFromString<Capabilities>(
                """{"questionBatches":true,"directPair":true}"""
            )
        val disabled = RiverPilotJson.decodeFromString<Capabilities>("""{"directPair":false}""")
        val omitted = RiverPilotJson.decodeFromString<Capabilities>("""{"questionBatches":true}""")

        assertEquals(true, enabled.directPair)
        assertEquals(false, disabled.directPair)
        assertNull(omitted.directPair)
    }

    @Test
    fun multiRelayProxyHubForAndCallViaRouteStrictlyToProxyingHub(): Unit = runBlocking {
        val hubConn = FakeConn { host, id, name, _ ->
            if (name == "direct_pair") {
                """{"type":"result","host":"$host","id":$id,"result":{"link":"river-pilot://pair?v=2&code=abc","host":"$host"}}"""
            } else {
                null
            }
        }
        val relay =
            MultiRelay(
                url = "wss://river-pilot.invalid/client",
                initialPairings = listOf(hubPairing),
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
                dispatcher = Dispatchers.Default.limitedParallelism(1),
                timing = fastTiming(),
            )
        try {
            relay.start()
            hubConn.incoming.trySend(
                hostsFrame("host-hub" to "Hub Desktop", "host-peer" to "Build VM")
            )
            withTimeout(5_000) {
                while (true) {
                    val update = relay.updates.receive()
                    if (
                        update is RelayUpdate.Hosts &&
                            update.hosts.map { it.id }.toSet() == setOf("host-hub", "host-peer")
                    ) {
                        break
                    }
                }
            }
            // Wait until publishSlotMaps completes right after recomputeAndPublishHosts.
            withTimeout(5_000) {
                while (relay.proxyHubFor("host-peer") != "host-hub") kotlinx.coroutines.delay(5)
            }

            assertNull(relay.proxyHubFor("host-hub"))
            assertEquals("host-hub", relay.proxyHubFor("host-peer"))

            val reply =
                relay.callVia("host-hub", "host-peer", "direct_pair", JsonObject(emptyMap()))
            assertEquals("host-peer", reply.jsonObject["host"]?.jsonPrimitive?.content)
            val sent =
                synchronized(hubConn.calls) {
                    assertEquals(
                        listOf("away_hosts", "direct_pair"),
                        hubConn.calls.map { it.second },
                    )
                    hubConn.calls.last()
                }
            assertEquals("host-peer", sent.first)
            assertEquals("direct_pair", sent.second)
            assertEquals(JsonObject(emptyMap()), sent.third)

            // Rejects wrong hub, direct host self-call, and unknown host.
            assertFailsWith<RelayError.NotConnected> {
                relay.callVia("host-other", "host-peer", "direct_pair", JsonObject(emptyMap()))
            }
            assertFailsWith<RelayError.NotConnected> {
                relay.callVia("host-hub", "host-hub", "direct_pair", JsonObject(emptyMap()))
            }
            assertFailsWith<RelayError.NotConnected> {
                relay.callVia("host-hub", "host-missing", "direct_pair", JsonObject(emptyMap()))
            }
            Unit
        } finally {
            relay.close()
        }
    }

    @Test
    fun directLinkExpectedHostIdRejectsMismatchedWelcomeAndClosesConnection(): Unit = runBlocking {
        val events = mutableListOf<DirectLink.Event>()
        val wrongConn = FakeConn()
        val wrongPairing = DirectPairing(null, epPeer, "host-wrong", "Wrong Box", "dev-wrong")
        val link =
            DirectLink(
                saved = null,
                routes = {
                    object : DirectRoute {
                        override val hasConnectDeadline = false

                        override suspend fun admit(
                            request: RelayRequest,
                            claim: PairingClaim?,
                            confirm: (digits: String) -> Unit,
                        ): Admission = Admission(wrongConn, wrongPairing)
                    }
                },
                events = { events.add(it) },
            )
        link.pair(peerLink, "Phone", expectedHostId = "host-peer")

        assertFailsWith<DirectRefusal> {
            link.open(RelayRequest("wss://river-pilot.invalid/client", 2_000))
        }
        assertTrue(wrongConn.closed, "Mismatched welcome connection must be closed immediately")
        assertTrue(events.none { it is DirectLink.Event.Paired })
        assertEquals(1, events.count { it is DirectLink.Event.PairingFailed })
    }

    @Test
    fun directLinkExpectedHostIdRejectsUnexpectedConfirmEvenIfRouteReturnsAdmission(): Unit =
        runBlocking {
            val events = mutableListOf<DirectLink.Event>()
            val conn = FakeConn()
            val link =
                DirectLink(
                    saved = null,
                    routes = {
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission {
                                confirm("123456")
                                return Admission(conn, peerPairing)
                            }
                        }
                    },
                    events = { events.add(it) },
                )
            link.pair(peerLink, "Phone", expectedHostId = "host-peer")

            assertFailsWith<Exception> {
                link.open(RelayRequest("wss://river-pilot.invalid/client", 2_000))
            }
            assertTrue(conn.closed, "Connection admitted after rejected confirm must be closed")
            assertTrue(events.none { it is DirectLink.Event.Confirm })
            assertTrue(events.none { it is DirectLink.Event.Paired })
            assertEquals(1, events.count { it is DirectLink.Event.PairingFailed })
        }

    @Test
    fun directLinkExpectedHostIdFailsSingleAttemptOnNoPathAndTimeoutWithCancellation(): Unit =
        runBlocking {
            val noPathEvents = mutableListOf<DirectLink.Event>()
            val noPathLink =
                DirectLink(
                    saved = null,
                    routes = {
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission = throw RelayError.NoPath("no route")
                        }
                    },
                    events = { noPathEvents.add(it) },
                )
            noPathLink.pair(peerLink, "Phone", expectedHostId = "host-peer")
            assertFailsWith<DirectRefusal> {
                noPathLink.open(RelayRequest("wss://river-pilot.invalid/client", 2_000))
            }
            assertEquals(1, noPathEvents.count { it is DirectLink.Event.PairingFailed })

            val timeoutEvents = mutableListOf<DirectLink.Event>()
            val dialCancelled = AtomicBoolean(false)
            val dials = AtomicInteger(0)
            val timeoutLink =
                DirectLink(
                    saved = null,
                    routes = {
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission {
                                dials.incrementAndGet()
                                try {
                                    awaitCancellation()
                                } catch (e: CancellationException) {
                                    dialCancelled.set(true)
                                    throw e
                                }
                            }
                        }
                    },
                    events = { timeoutEvents.add(it) },
                )
            timeoutLink.pair(peerLink, "Phone", expectedHostId = "host-peer")
            assertFailsWith<DirectRefusal> {
                timeoutLink.open(RelayRequest("wss://river-pilot.invalid/client", 80))
            }
            assertEquals(1, dials.get())
            assertTrue(dialCancelled.get())
            assertEquals(1, timeoutEvents.count { it is DirectLink.Event.PairingFailed })
        }

    @Test
    fun timedOutCallCleansPendingAndAllowsSwapIfIdleWithoutLateReply(): Unit = runBlocking {
        val directPairSent = CompletableDeferred<Long>()
        val replacementReady = CompletableDeferred<Unit>()
        val sawSwapWaiting = CompletableDeferred<Unit>()
        val replacementOpened = CompletableDeferred<Unit>()
        val opens = AtomicInteger(0)
        val initialConn =
            FakeConn(
                replacementReady = replacementReady,
                onReplacementAliveCheck = { waited -> if (!waited) sawSwapWaiting.complete(Unit) },
                onCall = { _, id, name, _ ->
                    if (name == "direct_pair") directPairSent.complete(id)
                    null
                },
            )
        val replacementConn =
            FakeConn(
                onCall = { host, id, _, _ ->
                    """{"type":"result","host":"$host","id":$id,"result":{"ok":true}}"""
                }
            )
        val client =
            RelayClient(
                url = "wss://river-pilot.invalid/client",
                opener =
                    WebSocketOpener {
                        when (opens.incrementAndGet()) {
                            1 -> initialConn
                            2 -> {
                                replacementOpened.complete(Unit)
                                replacementConn
                            }
                            else -> error("unexpected open")
                        }
                    },
                dispatcher = Dispatchers.Default.limitedParallelism(1),
                timing = fastTiming(),
            )
        try {
            client.start()
            withTimeout(5_000) {
                while (true) {
                    val update = client.updates.receive()
                    if (update == RelayUpdate.State(ConnectionState.Open)) break
                }
            }

            // Issue direct_pair that never receives a reply; while it is in flight, mark a
            // transport replacement ready so swapWhenIdle() parks waiting for pending to empty.
            val timedOut = async {
                assertFailsWith<TimeoutCancellationException> {
                    withTimeout(120) {
                        client.call("host-peer", "direct_pair", JsonObject(emptyMap()))
                    }
                }
            }
            withTimeout(5_000) { directPairSent.await() }
            replacementReady.complete(Unit)
            withTimeout(5_000) { sawSwapWaiting.await() }
            assertFalse(initialConn.closed, "swap must wait while direct_pair is pending")
            assertEquals(1, opens.get())

            // Timeout cancels the caller with NO late reply; pending must empty and swapIfIdle()
            // must complete the replacement immediately.
            timedOut.await()
            withTimeout(5_000) { replacementOpened.await() }
            withTimeout(5_000) { while (!initialConn.closed) kotlinx.coroutines.delay(5) }
            assertEquals(2, opens.get())

            val probe =
                withTimeout(5_000) { client.call("host-hub", "snapshot", JsonObject(emptyMap())) }
            assertEquals("true", probe.jsonObject["ok"]?.jsonPrimitive?.content)
        } finally {
            client.close()
        }
    }

    @Test
    fun timedOutCallViaLeavesHubOpenAndSafelyIgnoresLateReply(): Unit = runBlocking {
        val sentId = CompletableDeferred<Long>()
        val hubConn =
            FakeConn(
                onCall = { host, id, name, _ ->
                    when (name) {
                        "direct_pair" -> {
                            sentId.complete(id)
                            null
                        }
                        else -> """{"type":"result","host":"$host","id":$id,"result":{"ok":true}}"""
                    }
                }
            )
        val relay =
            MultiRelay(
                url = "wss://river-pilot.invalid/client",
                initialPairings = listOf(hubPairing),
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
                dispatcher = Dispatchers.Default.limitedParallelism(1),
                timing = fastTiming(),
            )
        try {
            relay.start()
            hubConn.incoming.trySend(
                hostsFrame("host-hub" to "Hub Desktop", "host-peer" to "Build VM")
            )
            withTimeout(5_000) {
                while (relay.proxyHubFor("host-peer") != "host-hub") kotlinx.coroutines.delay(5)
            }

            assertFailsWith<TimeoutCancellationException> {
                withTimeout(80) {
                    relay.callVia("host-hub", "host-peer", "direct_pair", JsonObject(emptyMap()))
                }
            }
            val lateId = withTimeout(5_000) { sentId.await() }
            assertFalse(hubConn.closed, "timeout must not disconnect the shared hub")

            // Deliver a late reply for the timed-out id and ensure subsequent hub RPCs still work.
            hubConn.incoming.trySend(
                """{"type":"result","host":"host-peer","id":$lateId,"result":{"link":"river-pilot://pair?v=2&code=late","host":"host-peer"}}"""
            )
            val followUp =
                withTimeout(5_000) { relay.call("host-hub", "snapshot", JsonObject(emptyMap())) }
            assertEquals("true", followUp.jsonObject["ok"]?.jsonPrimitive?.content)
            assertFalse(hubConn.closed)
        } finally {
            relay.close()
        }
    }

    @Test
    fun directPairingRollbackSafetyRoundTripsThroughExistingCodecWithStandardKeysOnly() {
        val json = peerPairing.json
        assertEquals(setOf("iroh", "irohFirst", "hostId", "hostName", "device"), json.keys)
        val restored = DirectPairing.from(json)
        assertEquals(peerPairing, restored)
    }
}
