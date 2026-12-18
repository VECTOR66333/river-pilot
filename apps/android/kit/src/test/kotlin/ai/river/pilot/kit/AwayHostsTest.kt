package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import org.junit.Rule
import org.junit.rules.TemporaryFolder

class AwayHostsTest {
    @get:Rule val temporary = TemporaryFolder()

    private val key = ThreadKey("peer", "t")
    private val peer = HostInfo(key.host, "Peer", 1, "1", online = false, synced = false)
    private val live = peer.copy(online = true)
    private val owner =
        Snapshot(
            listOf(thread(key.thread)),
            emptyList(),
            emptyList(),
            emptyMap(),
            capabilities = Capabilities(commands = true),
        )
    private val copy = owner.copy(capabilities = Capabilities(turns = false, items = true))
    private val stale = buildJsonObject {
        put("state", "offline")
        put("host", peer.name)
    }
    private val empty = JsonObject(emptyMap())

    private fun hosts(vararg hosts: HostInfo) = buildJsonObject {
        put("type", "hosts")
        put("hosts", hosts.toList().toJson())
    }

    @Test
    fun eachWelcomeSubscribesOnceAndALegacyRefusalStillServesTheLiveList() = runTest {
        val h = Harness(this)
        h.socket.welcomedBy = Fixtures.MAC
        h.connect(this) // FakeHost refuses unknown calls.
        val first = h.socket.calls("away_hosts").single()
        assertEquals(Fixtures.MAC, first.getValue("host").jsonPrimitive.content)
        assertEquals(empty, first.getValue("args"))
        assertTrue(h.mac().hasCurrentSnapshot)
        assertNull(h.store.error.value)
        h.socket.deliver(FakeHost.hostsFrame)
        runCurrent()
        assertEquals(1, h.socket.calls("away_hosts").size)
        val second = ScriptedSocket().apply { welcomedBy = Fixtures.MINI }
        h.opener.enqueue(second)
        h.socket.drop()
        advanceTimeBy(1000)
        runCurrent()
        assertEquals(
            Fixtures.MINI,
            second.calls("away_hosts").single().getValue("host").jsonPrimitive.content,
        )
    }

    @Test
    fun routingPrefersAnyLiveProxyAndWaitsForTheFullListBeforePruning() = runTest {
        val a = DirectPairing("wss://a.example/client", ByteArray(32) { 1 }, "a", "A", "device-a")
        val b = DirectPairing("wss://b.example/client", ByteArray(32) { 2 }, "b", "B", "device-b")
        val hubA = ScriptedSocket().apply { responder = { null } }
        val hubB = ScriptedSocket().apply { responder = { FakeHost.result(it, empty) } }
        val relay =
            MultiRelay(
                "wss://relay.test/client",
                listOf(a, b),
                routes = { address ->
                    FakeWssRoute().apply {
                        scripts += {
                            if (address == a.pinned) Admission(hubA, a) else Admission(hubB, b)
                        }
                    }
                },
                dispatcher = StandardTestDispatcher(testScheduler),
            )
        try {
            relay.start()
            runCurrent()
            hubA.deliver(hosts(HostInfo("a", "A", 1, "1")))
            hubB.deliver(hosts(HostInfo("b", "B", 1, "1")))
            runCurrent()
            assertNull(relay.settledHostIds.value)
            // A capable hub's live snapshot can beat the subscription reply. A peer's
            // legacy snapshot on that same socket cannot settle the hub's list either.
            val capable = owner.copy(capabilities = Capabilities(awayHosts = true))
            hubA.responder = { FakeHost.result(it, capable.toJson()) }
            relay.call("a", "snapshot")
            runCurrent()
            assertNull(relay.settledHostIds.value)
            hubA.deliver(hosts(HostInfo("a", "A", 1, "1"), live))
            runCurrent()
            hubA.responder = { FakeHost.result(it, owner.toJson()) }
            relay.call(key.host, "snapshot")
            runCurrent()
            assertNull(relay.settledHostIds.value)
            hubA.deliver(hosts(peer))
            hubA.deliver(FakeHost.result(hubA.calls("away_hosts").single(), empty))
            runCurrent()
            assertEquals(setOf("a", "b", key.host), relay.settledHostIds.value)
            assertIs<ConnectionState.Offline>(relay.hostConnections.value[key.host])
            assertNull(relay.proxyHubFor(key.host))
            assertFailsWith<RelayError.NotConnected> { relay.call(key.host, "command") }
            assertFailsWith<RelayError.NotConnected> { relay.callVia("a", key.host, "direct_pair") }
            hubB.deliver(hosts(live)) // Still syncing, but reachable.
            runCurrent()
            assertEquals("b", relay.proxyHubFor(key.host))
            assertEquals(ConnectionState.Open, relay.hostConnections.value[key.host])
            relay.call(key.host, "command")
            assertEquals(1, hubB.calls("command").size)
            hubA.deliver(FakeHost.event(empty, key.host, "ignored"))
            hubB.deliver(FakeHost.event(empty, key.host, "live"))
            runCurrent()
            val updates = generateSequence { relay.updates.tryReceive().getOrNull() }.toList()
            assertEquals(
                listOf("live"),
                updates.filterIsInstance<RelayUpdate.Event>().map { it.event },
            )
            hubB.deliver(hosts())
            runCurrent()
            assertNull(relay.proxyHubFor(key.host))
            hubA.responder = { FakeHost.result(it, copy.toJson()) }
            assertEquals(copy, relay.call(key.host, "snapshot").decode<Snapshot>())
            assertTrue(hubA.calls("command").isEmpty())
        } finally {
            relay.close()
        }
    }

    @Test
    fun replicaArrivingBeforeTheAwayListingCannotDeleteAPendingMessage() = runTest {
        val directory = temporary.newFolder()
        val disk = PhoneStorage(directory, "wss://relay.test/client")
        val send =
            PendingSend(item("pending", ItemKind.User, seq = 1), commandId = "saved", queuedAt = 0L)
        disk.writeOutbox(listOf(PhoneStorage.Envelope(key.host, send)))
        // offline_phone_capabilities from the hub. Its replica predates this thread.
        val missing =
            copy.copy(
                threads = emptyList(),
                capabilities =
                    Capabilities(
                        commands = false,
                        newThreads = false,
                        questionBatches = false,
                        items = true,
                        turns = false,
                    ),
            )
        val h =
            Harness(
                this,
                storageDirectory = directory,
                responder = { call -> FakeHost.result(call, missing.toJson()) },
            )
        val synced = mutableListOf<String>()
        h.store.onHostSynced = { synced.add(it) }
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        val host = assertNotNull(h.store.host(key.host))
        assertTrue(host.hubCopy)
        assertFalse(host.online || host.syncing || host.hasCurrentSnapshot)
        assertFalse(h.store.act(key.host, Action.StopAll))
        h.socket.deliver(hosts(peer))
        runCurrent()
        assertTrue(synced.isEmpty())
        assertEquals(listOf(send), h.store.pending.value[key])
        assertEquals(listOf(PhoneStorage.Envelope(key.host, send)), disk.readOutbox())
        assertTrue(h.socket.calls("command").isEmpty())
        h.socket.responder = { call ->
            FakeHost.result(
                call,
                if (call.getValue("call").jsonPrimitive.content == "snapshot") owner.toJson()
                else empty,
            )
        }
        h.socket.deliver(hosts(live))
        runCurrent()
        assertEquals(listOf(key.host), synced)
        assertEquals(1, h.socket.calls("command").size)
        assertTrue(h.store.pending.value.isEmpty())
    }

    @Serializable
    private data class LegacyConversation(
        val host: String,
        val thread: String,
        val before: Long?,
        val items: List<Item>,
    )

    @Serializable
    private data class LegacySidebar(
        val id: String,
        val name: String,
        val lastSeen: Long,
        val snapshot: Snapshot,
    )

    @Test
    fun rollbackCannotAcknowledgeAPendingRequestFromAReplicaCache() {
        val directory = temporary.newFolder()
        val disk = PhoneStorage(directory, "wss://relay.test/client")
        val request = item("pending", ItemKind.User, seq = 1)
        val send = PendingSend(request, commandId = "command", queuedAt = 0L)
        val queued = listOf(PhoneStorage.Envelope(key.host, send))
        disk.writeOutbox(queued)
        val replica =
            HostState(
                key.host,
                "Peer",
                online = false,
                lastSeen = 1,
                snapshot = copy,
                hubCopy = true,
            )
        val page = TranscriptState(loaded = true, hubCopy = true).withItems(listOf(request))
        disk.saveSidebar(replica)
        disk.saveConversation(key, page)
        val folder = directory.listFiles()!!.single()
        fun legacyPage() =
            RiverPilotJson.decodeFromString<LegacyConversation>(
                folder.resolve("threads").listFiles()!!.single().readText()
            )
        fun legacySidebar() =
            RiverPilotJson.decodeFromString<LegacySidebar>(
                folder.resolve("sidebar").listFiles()!!.single().readText()
            )
        assertFailsWith<SerializationException> { legacyPage() }
        assertFailsWith<SerializationException> { legacySidebar() }
        assertEquals(request.id, disk.readCache().transcripts.getValue(key).items.single().id)
        assertEquals(queued, disk.readOutbox())
        disk.saveSidebar(replica.copy(snapshot = owner, hubCopy = false))
        disk.saveConversation(key, page.copy(hubCopy = false))
        assertEquals(
            owner.copy(warps = replica.warps, repoUrls = replica.repoUrls),
            legacySidebar().snapshot,
        )
        assertEquals(request.id, legacyPage().items.single().id)
    }

    @Test
    fun hubPagesAreReadableButNeverConfirmOrDrainTheOutboxUntilLiveSync() = runTest {
        val directory = temporary.newFolder()
        val disk = PhoneStorage(directory, "wss://relay.test/client")
        val request = item("pending", ItemKind.User, seq = 1)
        val send = PendingSend(request, commandId = "command", queuedAt = 0L)
        disk.writeOutbox(listOf(PhoneStorage.Envelope(key.host, send)))
        var away = true
        val h =
            Harness(
                this,
                storageDirectory = directory,
                responder = { call ->
                    when (call.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(call, (if (away) copy else owner).toJson())
                        "transcript_page" ->
                            FakeHost.result(
                                call,
                                if (away)
                                    TranscriptPage(key.thread, listOf(request), stale = stale)
                                        .toJson()
                                else
                                    TranscriptPage(key.thread, listOf(item("fresh", seq = 1)))
                                        .toJson(),
                            )
                        "command" -> FakeHost.result(call, empty)
                        else -> error("unexpected call: $call")
                    }
                },
            )
        val synced = mutableListOf<String>()
        h.store.onHostSynced = { synced.add(it) }
        h.store.start()
        h.socket.deliver(hosts(peer))
        runCurrent()
        val host = assertNotNull(h.store.host(key.host))
        assertTrue(host.hubCopy)
        assertFalse(host.online || host.syncing || host.hasCurrentSnapshot)
        assertEquals(copy, host.snapshot)
        assertEquals(
            buildJsonObject { put("retired", false) },
            h.socket.calls("snapshot").single()["args"],
        )
        assertFailsWith<RelayError.NotConnected> { h.relay.call(key.host, "act") }
        assertFalse(h.store.act(key.host, Action.StopAll))
        h.store.ensureTranscript(key)
        runCurrent()
        h.store.ensureTranscript(key)
        h.socket.deliver(hosts(peer))
        runCurrent()
        assertTrue(h.store.transcript(key).hubCopy)
        assertEquals(listOf(request), h.store.transcript(key).items)
        assertTrue(assertIs<ThreadSyncStatus.HostAway>(h.store.currentSyncStatus(key)).hubCopy)
        assertEquals(listOf(send), h.store.pending.value[key])
        assertEquals(
            listOf("snapshot", "transcript_page"),
            h.socket.sent.map { it.getValue("call").jsonPrimitive.content },
        )
        assertTrue(synced.isEmpty())
        h.store.flushCache()?.join()
        val saved = disk.readCache()
        assertTrue(saved.hosts.single().hubCopy)
        assertTrue(saved.transcripts.getValue(key).hubCopy)
        away = false
        h.socket.deliver(hosts(live))
        runCurrent()
        val fresh = assertNotNull(h.store.host(key.host))
        assertTrue(fresh.online && fresh.hasCurrentSnapshot && !fresh.hubCopy)
        assertEquals(2, fresh.syncGeneration)
        assertEquals(listOf(key.host), synced)
        assertEquals("fresh", h.store.transcript(key).items.single().id)
        assertFalse(h.store.transcript(key).hubCopy)
        assertEquals(ThreadSyncStatus.UpToDate, h.store.currentSyncStatus(key))
        assertEquals(
            "command",
            h.socket
                .calls("command")
                .single()
                .getValue("args")
                .jsonObject
                .getValue("command")
                .jsonObject
                .getValue("id")
                .jsonPrimitive
                .content,
        )
        assertTrue(h.store.pending.value.isEmpty())
    }

    @Test
    fun retainOwnerPageWhileAwayAndReadEarlierFromTheHub() = runTest {
        val h =
            Harness(
                this,
                responder = { call ->
                    when (call.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(call, owner.toJson())
                        "transcript_page" ->
                            FakeHost.result(
                                call,
                                TranscriptPage(key.thread, listOf(item("new", seq = 2)), before = 2)
                                    .toJson(),
                            )
                        else -> error("unexpected call: $call")
                    }
                },
            )
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        h.store.ensureTranscript(key)
        runCurrent()
        h.socket.responder = { call ->
            when (call.getValue("call").jsonPrimitive.content) {
                "snapshot" -> FakeHost.result(call, copy.toJson())
                "transcript_page" ->
                    FakeHost.result(
                        call,
                        TranscriptPage(key.thread, listOf(item("old", seq = 1)), stale = stale)
                            .toJson(),
                    )
                else -> error("unexpected call: $call")
            }
        }
        h.socket.deliver(hosts(peer))
        runCurrent()
        assertTrue(h.store.queuesSends(key).not()) // No persistent storage in this harness.
        assertEquals(true, h.store.host(key.host)?.snapshot?.capabilities?.commands)
        assertFalse(h.store.transcript(key).hubCopy)
        assertEquals(1, h.socket.calls("transcript_page").size)
        assertTrue(h.store.loadEarlier(key))
        runCurrent()
        assertEquals(
            "2",
            h.socket
                .calls("transcript_page")
                .last()
                .getValue("args")
                .jsonObject
                .getValue("before")
                .jsonPrimitive
                .content,
        )
        assertEquals(listOf("old", "new"), h.store.transcript(key).items.map { it.id })
        assertTrue(h.store.transcript(key).hubCopy)
        assertFalse(h.store.loadEarlier(key))
    }

    @Test
    fun reconnectRefreshesCopiesAndUnlistingPrunesDiskWithoutDeletingTheOutbox() = runTest {
        val directory = temporary.newFolder()
        val disk = PhoneStorage(directory, "wss://relay.test/client")
        val send =
            PendingSend(item("wait", ItemKind.User, seq = 1), commandId = "cmd", queuedAt = 0L)
        val pending = listOf(PhoneStorage.Envelope(key.host, send))
        disk.writeOutbox(pending)
        val h =
            Harness(
                this,
                storageDirectory = directory,
                responder = { call ->
                    when (call.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(call, copy.toJson())
                        "transcript_page" ->
                            FakeHost.result(
                                call,
                                TranscriptPage(key.thread, listOf(item("old", seq = 1))).toJson(),
                            )
                        else -> error("unexpected call: $call")
                    }
                },
            )
        h.store.start()
        h.socket.deliver(hosts(peer))
        runCurrent()
        h.store.ensureTranscript(key)
        runCurrent()
        h.store.flushCache()?.join()
        assertTrue(disk.readCache().transcripts.getValue(key).hubCopy)
        val second =
            ScriptedSocket().apply {
                responder = { call ->
                    when (call.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(call, copy.toJson())
                        "transcript_page" ->
                            FakeHost.result(
                                call,
                                TranscriptPage(key.thread, listOf(item("newer", seq = 2))).toJson(),
                            )
                        else -> error("unexpected call: $call")
                    }
                }
            }
        h.opener.enqueue(second)
        h.socket.drop()
        runCurrent()
        assertTrue(h.store.transcript(key).hubCopy)
        assertFalse(h.store.loadEarlier(key))
        second.deliver(hosts(peer))
        advanceTimeBy(1000)
        runCurrent()
        assertEquals("newer", h.store.transcript(key).items.single().id)
        assertTrue(h.store.transcript(key).hubCopy)
        h.store.pruneUnownedCachedHosts(setOf(key.host))
        assertTrue(h.store.host(key.host)?.hubCopy == true)
        second.deliver(hosts())
        runCurrent()
        h.store.pruneUnownedCachedHosts(emptySet())
        runCurrent()
        assertNull(h.store.host(key.host))
        assertFalse(h.store.transcript(key).loaded)
        assertTrue(disk.readCache().hosts.isEmpty())
        assertTrue(disk.readCache().transcripts.isEmpty())
        assertEquals(pending, disk.readOutbox())
    }

    @Test
    fun staleMarkerOnAPageRacingTheHostListDoesNotShowUpToDate() = runTest {
        val h =
            Harness(
                this,
                responder = { call ->
                    when (call.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(call, owner.toJson())
                        "transcript_page" ->
                            FakeHost.result(
                                call,
                                TranscriptPage(
                                        key.thread,
                                        listOf(item("old", seq = 1)),
                                        stale = stale,
                                    )
                                    .toJson(),
                            )
                        else -> error("unexpected call: $call")
                    }
                },
            )
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        h.store.ensureTranscript(key)
        runCurrent()
        assertFalse(assertNotNull(h.store.host(key.host)).hubCopy)
        assertTrue(h.store.transcript(key).hubCopy)
        assertTrue(assertIs<ThreadSyncStatus.HostAway>(h.store.currentSyncStatus(key)).hubCopy)
    }

    @Test
    fun refusalIsQuietAndLateCopiesCannotResurrectForgottenHostsOrReplaceLiveData() = runTest {
        val h = Harness(this, responder = { FakeHost.error(it, "no copy") })
        h.store.start()
        h.socket.deliver(hosts(peer))
        runCurrent()
        h.socket.deliver(hosts(peer))
        runCurrent()
        assertEquals(1, h.socket.calls("snapshot").size)
        assertNull(h.store.host(key.host))
        assertNull(h.store.error.value)
        h.socket.responder = null
        h.socket.deliver(hosts())
        h.socket.deliver(hosts(peer))
        runCurrent()
        val forgotten = h.socket.calls("snapshot").last()
        h.store.forgetHosts(setOf(key.host))
        h.socket.deliver(FakeHost.result(forgotten, copy.toJson()))
        runCurrent()
        assertNull(h.store.host(key.host))
        h.socket.deliver(hosts(peer))
        runCurrent()
        val late = h.socket.calls("snapshot").last()
        h.socket.responder = { FakeHost.result(it, owner.toJson()) }
        h.socket.deliver(hosts(live))
        runCurrent()
        h.socket.deliver(FakeHost.result(late, copy.toJson()))
        runCurrent()
        assertEquals(owner, h.store.host(key.host)?.snapshot)
        assertTrue(h.store.host(key.host)?.hasCurrentSnapshot == true)
    }
}
