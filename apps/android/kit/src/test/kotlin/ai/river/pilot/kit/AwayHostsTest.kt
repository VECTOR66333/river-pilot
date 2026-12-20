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
import kotlinx.coroutines.test.TestScope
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
    fun ownerOnlyCopiesKeepTheDesktopOrderThroughRestartUntilTheNextSidebar() = runTest {
        val directory = temporary.newFolder()
        val disk = PhoneStorage(directory, "wss://relay.test/client")
        val vm = HostInfo("vm", "VM", 1, "1")
        val sidebar =
            listOf("second" to peer.id, "remote" to vm.id, "first" to peer.id, "gone" to peer.id)
                .mapIndexed { index, (id, host) ->
                    SidebarThread(
                        id,
                        host,
                        id,
                        Placement.Active,
                        index,
                        status = ThreadStatus.Idle,
                        unread = false,
                    )
                }
        val desktop =
            owner.copy(
                threads = sidebar.filter { it.host == peer.id }.map { it.thread },
                sidebarThreads = sidebar.reversed(),
            )
        val proxy =
            copy.copy(
                threads = listOf(thread("first"), thread("second", position = 1)),
                capabilities = Capabilities(placementUndo = true, placementEdits = true),
            )
        val remote = owner.copy(threads = listOf(thread("new"), thread("remote", position = 1)))
        var response = desktop
        val h =
            Harness(
                this,
                storageDirectory = directory,
                responder = { call ->
                    if (call.getValue("call").jsonPrimitive.content == "command")
                        return@Harness null
                    val data =
                        if (call.getValue("host").jsonPrimitive.content == vm.id) remote
                        else response
                    FakeHost.result(call, data.toJson())
                },
            )
        fun order(states: List<HostState>, selected: String? = null) =
            ThreadTriage.sections(states, selected, Placement.Active, peer.id)
                .flatMap { it.rows }
                .map { it.thread.id }
        h.store.start()
        h.socket.deliver(hosts(live, vm))
        runCurrent()
        assertEquals(listOf("second", "remote", "first", "gone", "new"), order(h.store.hosts.value))

        response = proxy
        h.socket.deliver(hosts(peer, vm))
        runCurrent()
        assertTrue(h.store.host(peer.id)!!.hubCopy)
        val expected = listOf("second", "remote", "first", "new")
        assertEquals(expected, order(h.store.hosts.value))
        assertEquals(listOf("second", "first"), order(h.store.hosts.value, peer.id))
        h.store.flushCache()?.join()
        assertEquals(expected, order(disk.readCache().hosts))

        // The owner, unlike the offline copy, still has the saved order before the move.
        response = proxy.copy(threads = listOf(thread("first", position = 2), thread("second")))
        h.socket.deliver(hosts(live, vm))
        runCurrent()
        assertFalse(h.store.host(peer.id)!!.hubCopy)
        assertEquals(expected, order(h.store.hosts.value))
        fun move(placement: Placement, position: Int) {
            val row = thread("second", placement = placement, position = position)
            response = proxy.copy(threads = listOf(thread("first", position = 2), row))
            h.socket.deliver(
                FakeHost.event(
                    buildJsonObject {
                        put("kind", "thread")
                        put("threadId", row.id)
                        put("thread", row.toJson())
                    },
                    peer.id,
                )
            )
            runCurrent()
        }
        val generation = h.store.host(peer.id)!!.syncGeneration
        val undo = h.store.placementUndo
        undo.place(ThreadKey(peer.id, "second"), Placement.Active, Placement.Backlog) { false }
        runCurrent()
        h.socket.deliver(
            FakeHost.result(
                h.socket.calls("command").single(),
                thread("second", placement = Placement.Backlog).toJson(),
            )
        )
        move(Placement.Backlog, 0)
        // Reading positions must not invalidate confirmations or reload open transcripts.
        assertEquals(generation, h.store.host(peer.id)!!.syncGeneration)
        assertTrue(undo.undoLatest())
        runCurrent()
        h.socket.deliver(FakeHost.result(h.socket.calls("command")[1], thread("second").toJson()))
        move(Placement.Active, 0)
        assertTrue(undo.moves.value.isEmpty())
        assertEquals(expected, order(h.store.hosts.value))
        // A live owner reports the post-Undo positions, unlike the hub's earlier offline copy.
        response = proxy.copy(threads = listOf(thread("first", position = 2), thread("second")))
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(expected, order(h.store.hosts.value))
        move(Placement.Backlog, 0)
        move(Placement.Active, 2)
        assertEquals(listOf("first", "second"), order(h.store.hosts.value, peer.id))
        // The same Undo can arrive in a refresh instead of a separate thread event.
        move(Placement.Backlog, 0)
        response = proxy.copy(threads = listOf(thread("first", position = 2), thread("second")))
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(expected, order(h.store.hosts.value))
        response =
            desktop.copy(
                sidebarThreads = sidebar.take(3).map { it.copy(position = 2 - it.position!!) }
            )
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("first", "remote", "second", "new"), order(h.store.hosts.value))

        // An explicitly empty desktop, unlike a proxy that omitted the field, clears the layout.
        response = desktop.copy(threads = emptyList(), sidebarThreads = emptyList())
        h.store.resync(peer.id)
        runCurrent()
        response = proxy
        h.socket.deliver(hosts(peer, vm))
        runCurrent()
        assertFalse(h.store.host(peer.id)!!.hasSidebarOrder)
        assertEquals(listOf("first", "second", "new", "remote"), order(h.store.hosts.value))
    }

    @Test
    fun ownerSlotsReflectDeletedRowsArrivalsAndLiveReorders() = runTest {
        val rows = listOf(thread("removed"), thread("a", position = 1), thread("b", position = 2))
        var data =
            owner.copy(
                threads = rows,
                sidebarThreads =
                    rows.map {
                        SidebarThread(
                            it.id,
                            peer.id,
                            it.title,
                            it.placement,
                            it.position,
                            status = it.status,
                            unread = false,
                        )
                    },
            )
        val h = Harness(this, responder = { call -> FakeHost.result(call, data.toJson()) })
        fun order() =
            ThreadGrouping.byWarp(h.store.hosts.value, peer.id, Placement.Active)
                .flatMap { it.rows }
                .map { it.thread.id }
        fun event(id: String, row: RiverPilotThread?) {
            h.socket.deliver(
                FakeHost.event(
                    buildJsonObject {
                        put("kind", if (row == null) "threadDeleted" else "thread")
                        put("threadId", id)
                        if (row == null) put("deleted", true) else put("thread", row.toJson())
                    },
                    peer.id,
                )
            )
            runCurrent()
        }
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        data = data.copy(sidebarThreads = null)
        h.store.resync(peer.id)
        runCurrent()
        event("removed", null)
        // Replica events carry the forwarding hub's position, even for a title edit.
        val beforeTitle = h.socket.calls("snapshot").size
        event("b", thread("b", position = 0).copy(title = "Changed"))
        assertEquals(beforeTitle, h.socket.calls("snapshot").size)
        assertEquals(listOf("a", "b"), order())
        data = data.copy(threads = listOf(thread("a"), thread("b", placement = Placement.Backlog)))
        event("b", data.threads.last())
        data = data.copy(threads = listOf(thread("a"), thread("b", position = 1)))
        event("b", thread("b", position = 1))
        assertEquals(listOf("a", "b"), order())
        event("c", thread("c", position = 0))
        assertEquals(listOf("a", "b", "c"), order())
        event("c", thread("c", position = 2))
        event("d", thread("d", placement = Placement.Backlog))
        data =
            data.copy(
                threads =
                    data.threads + listOf(thread("c", position = 2), thread("d", position = 3))
            )
        event("d", thread("d", position = 0))
        assertEquals(listOf("a", "b", "c", "d"), order())
        // The next owner snapshot, not the relay's event, confirms the move to position zero.
        data =
            data.copy(
                threads =
                    listOf("d", "a", "b", "c").mapIndexed { index, id ->
                        thread(id, position = index)
                    }
            )
        event("a", thread("a", position = 1))
        assertEquals(listOf("d", "a", "b", "c"), order())
        val calls = h.socket.calls("snapshot").size
        event("a", thread("a", position = 1, title = "Changed"))
        assertEquals(calls, h.socket.calls("snapshot").size)
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("d", "a", "b", "c"), order())
        data =
            data.copy(
                threads = listOf(thread("c"), thread("a", position = 1), thread("d", position = 2))
            )
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("c", "a", "d"), order())
    }

    @Test
    fun undoRestoresBetweenNeighborsAcrossAFilteredSlot() = runTest {
        val rows =
            listOf(
                thread("a"),
                thread("hidden", position = 1),
                thread("b", position = 2),
                thread("c", position = 3),
            )
        val sidebar =
            rows.map {
                SidebarThread(
                    it.id,
                    peer.id,
                    it.title,
                    it.placement,
                    it.position,
                    status = it.status,
                    unread = false,
                )
            }
        var data = owner.copy(threads = rows, sidebarThreads = sidebar)
        val h = Harness(this, responder = { call -> FakeHost.result(call, data.toJson()) })
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        val visible = rows.filterNot { it.id == "hidden" }
        fun refresh(middle: RiverPilotThread) {
            data = owner.copy(threads = listOf(visible.first(), middle, visible.last()))
            h.store.resync(peer.id)
            runCurrent()
        }
        refresh(visible[1])
        refresh(visible[1].copy(placement = Placement.Backlog))
        refresh(visible[1])
        fun order() =
            ThreadGrouping.byWarp(h.store.hosts.value, peer.id, Placement.Active)
                .flatMap { it.rows }
                .map { it.thread.id }
        assertEquals(listOf("a", "b", "c"), order())
        // Retired threads can be represented by a title alone until Undo restores them.
        data =
            owner.copy(
                threads = listOf(visible.first(), visible.last()),
                retiredTitles = mapOf("b" to "B"),
            )
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("a", "c"), order())
        refresh(visible[1])
        assertEquals(listOf("a", "b", "c"), order())
    }

    private inner class ProxySidebar(private val scope: TestScope, vararg ids: String) {
        private val vm = live.copy(id = "vm")
        val sidebar =
            ids.mapIndexed { index, id ->
                SidebarThread(
                    id,
                    if (id == "r") vm.id else peer.id,
                    id,
                    Placement.Active,
                    index,
                    status = ThreadStatus.Idle,
                    unread = false,
                )
            }
        val rows = sidebar.filter { it.host == peer.id }.map { it.thread }
        private var desktop = owner.copy(threads = rows, sidebarThreads = sidebar)
        var remote = owner.copy(threads = listOf(thread("r")))
        val h =
            Harness(
                scope,
                responder = { call ->
                    FakeHost.result(
                        call,
                        (if (call["host"]?.jsonPrimitive?.content == vm.id) remote else desktop)
                            .toJson(),
                    )
                },
            )

        init {
            h.store.start()
            h.socket.deliver(hosts(live, vm))
            scope.runCurrent()
            refresh(rows)
        }

        fun refresh(threads: List<RiverPilotThread>, full: List<SidebarThread>? = null) {
            desktop = owner.copy(threads = threads, sidebarThreads = full)
            h.store.resync(peer.id)
            scope.runCurrent()
        }

        fun slots() = h.store.host(peer.id)!!.savedOrder?.map { it.key.thread }

        fun order() =
            ThreadGrouping.byWarp(
                    h.store.hosts.value,
                    placement = Placement.Active,
                    preferredOrderingHost = peer.id,
                )
                .flatMap { it.rows }
                .map { it.thread.id }
    }

    @Test
    fun proxyRefreshPreservesUndoAcrossHiddenAndPeerRows() = runTest {
        val p = ProxySidebar(this, "a", "hidden", "b", "r")
        val visible = p.rows.filterNot { it.id == "hidden" }
        p.refresh(visible)
        assertEquals(listOf("a", "b", "r"), p.order())
        p.refresh(listOf(visible.first(), visible.last().copy(placement = Placement.Backlog)))
        assertEquals(listOf("a", "r"), p.order())
        p.refresh(visible)
        assertEquals(listOf("a", "b", "r"), p.order())
        p.refresh(p.rows)
        assertEquals(listOf("a", "hidden", "b", "r"), p.order())
        // A later move to the end is not Undo: the owner position rules out the old slot.
        p.refresh(listOf(visible.first(), visible.last().copy(placement = Placement.Backlog)))
        p.refresh(listOf(visible.first(), visible.last().copy(position = 3)))
        assertEquals(listOf("a", "r", "b"), p.order())
    }

    @Test
    fun undoAfterTombstonesAndRenumberingKeepsThePeerFirst() = runTest {
        val p = ProxySidebar(this, "x", "y", "r", "b", "c")
        for (id in listOf("x", "y")) {
            p.h.socket.deliver(
                FakeHost.event(
                    buildJsonObject {
                        put("kind", "threadDeleted")
                        put("threadId", id)
                        put("deleted", true)
                    },
                    peer.id,
                )
            )
        }
        runCurrent()
        assertEquals(listOf("r", "b", "c"), p.slots())
        checkRenumberedUndo(p)
    }

    @Test
    fun undoAfterSnapshotOnlyDeletionKeepsThePeerFirst() = runTest {
        val p = ProxySidebar(this, "x", "y", "r", "b", "c")
        p.refresh(p.rows.takeLast(2))
        checkRenumberedUndo(p)
        assertEquals(listOf("x", "y", "r", "b", "c"), p.slots())
    }

    @Test
    fun undoAfterSnapshotOnlyDeletionWithoutAnOwnerSuccessor() = runTest {
        val p = ProxySidebar(this, "x", "y", "r", "b")
        p.refresh(p.rows.takeLast(1))
        val expected = listOf("r", "b")
        assertEquals(expected, p.order())
        p.refresh(listOf(thread("b", placement = Placement.Backlog)))
        assertEquals(listOf("r"), p.order())
        repeat(2) {
            p.refresh(listOf(thread("b", position = 1)))
            assertEquals(expected, p.order())
        }
    }

    private fun checkRenumberedUndo(p: ProxySidebar) {
        val expected = listOf("r", "b", "c")
        assertEquals(expected, p.order())
        p.refresh(listOf(thread("b", placement = Placement.Backlog), thread("c", position = 4)))
        assertEquals(listOf("r", "c"), p.order())
        val restored = listOf(thread("b", position = 1), thread("c", position = 2))
        p.refresh(restored)
        assertEquals(expected, p.order())
        p.refresh(restored)
        assertEquals(expected, p.order())
    }

    @Test
    fun realSidebarDropsAnOmittedPeerSlotWithoutATombstone() = runTest {
        val p = ProxySidebar(this, "a", "r", "b")
        p.remote = owner.copy(threads = emptyList())
        p.h.store.resync("vm")
        runCurrent()
        p.refresh(p.rows)
        assertEquals(listOf("a", "b"), p.order())
        assertEquals(listOf("a", "r", "b"), p.slots())
        p.refresh(p.rows, p.sidebar.filterNot { it.id == "r" })
        assertNull(p.slots())
        p.refresh(p.rows)
        assertEquals(listOf("a", "b"), p.slots())
        assertEquals(listOf("a", "b"), p.order())
    }

    @Test
    fun firstLiveProxyReordersOnlyOwnerSlotsAfterRestart() = runTest {
        restartWithOrder(full = true)
    }

    @Test
    fun proxySnapshotReordersWhileThePhoneIsClosed() = runTest { restartWithOrder(full = false) }

    @Test
    fun missingPositionsKeepSlotsUntilTheOwnerConfirmsThem() = runTest {
        restartWithOrder(full = true, missing = true)
    }

    @Test
    fun hubPositionsKeepSlotsUntilTheOwnerConfirmsThem() = runTest {
        restartWithOrder(full = true, away = true)
    }

    private fun kotlinx.coroutines.test.TestScope.restartWithOrder(
        full: Boolean,
        missing: Boolean = false,
        away: Boolean = false,
    ) {
        val directory = temporary.newFolder()
        val disk = PhoneStorage(directory, "wss://relay.test/client")
        val vm = live.copy(id = "vm")
        val rows = listOf(thread("a"), thread("b", position = 2))
        val sidebar =
            listOf("a", "vm", "b").mapIndexed { index, id ->
                SidebarThread(
                    id,
                    if (id == "vm") vm.id else peer.id,
                    id,
                    Placement.Active,
                    index,
                    status = ThreadStatus.Idle,
                    unread = false,
                )
            }
        val old = owner.copy(threads = rows, sidebarThreads = sidebar.takeIf { full })
        disk.saveSidebar(
            HostState(
                peer.id,
                peer.name,
                false,
                0,
                old,
                savedOrder =
                    if (full) null
                    else sidebar.map { SidebarPosition(ThreadKey(it.host, it.id), it.placement) },
            )
        )
        val next = owner.copy(threads = listOf(thread("b"), thread("a", position = 2)))
        var reply =
            if (missing) next.copy(threads = next.threads.map { it.copy(position = null) })
            else next
        var remote = owner.copy(threads = listOf(thread("vm")))
        val h =
            Harness(
                this,
                storageDirectory = directory,
                responder = { call ->
                    FakeHost.result(
                        call,
                        (if (call["host"]?.jsonPrimitive?.content == vm.id) remote else reply)
                            .toJson(),
                    )
                },
            )
        fun order() =
            ThreadGrouping.byWarp(
                    h.store.hosts.value,
                    placement = Placement.Active,
                    preferredOrderingHost = peer.id,
                )
                .flatMap { it.rows }
                .map { it.thread.id }
        h.store.start()
        runCurrent()
        assertTrue(h.store.host(peer.id)!!.hasSidebarOrder)
        h.socket.deliver(hosts(if (away) peer else live, vm))
        runCurrent()
        if (missing || away) {
            assertEquals(listOf("a", "vm", "b"), order())
            reply = next
            if (away) h.socket.deliver(hosts(live, vm)) else h.store.resync(peer.id)
            runCurrent()
        }
        assertEquals(listOf("b", "vm", "a"), order())
        // A refresh while the peer row is in Backlog must not discard its Active slot for Undo.
        remote = owner.copy(threads = listOf(thread("vm", placement = Placement.Backlog)))
        h.store.resync(vm.id)
        runCurrent()
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("b", "a"), order())
        remote = owner.copy(threads = listOf(thread("vm")))
        h.store.resync(vm.id)
        runCurrent()
        assertEquals(listOf("b", "vm", "a"), order())
    }

    @Test
    fun newProxyRowsFollowTheSavedRowsInOwnerOrder() = runTest {
        val existing = thread("first", position = 2)
        val sidebar =
            SidebarThread(
                existing.id,
                peer.id,
                existing.title,
                existing.placement,
                existing.position,
                status = existing.status,
                unread = false,
            )
        var data = owner.copy(threads = listOf(existing), sidebarThreads = listOf(sidebar))
        val h = Harness(this, responder = { call -> FakeHost.result(call, data.toJson()) })
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        data = data.copy(sidebarThreads = null)
        h.store.resync(peer.id)
        runCurrent()
        val before = h.socket.calls("snapshot").size
        val stale = data
        h.socket.responder = { null }
        for ((index, id) in listOf("z", "b").withIndex()) {
            data = data.copy(threads = data.threads + thread(id, position = index))
            h.socket.deliver(
                FakeHost.event(
                    buildJsonObject {
                        put("kind", "thread")
                        put("threadId", id)
                        put("thread", thread(id, position = 1 - index).toJson())
                    },
                    peer.id,
                )
            )
            runCurrent()
        }
        // The second arrival needs a trailing read, not a second request in flight.
        assertEquals(before + 1, h.socket.calls("snapshot").size)
        h.socket.responder = { call -> FakeHost.result(call, data.toJson()) }
        h.socket.deliver(FakeHost.result(h.socket.calls("snapshot").last(), stale.toJson()))
        runCurrent()
        assertEquals(before + 2, h.socket.calls("snapshot").size)
        val sections = ThreadGrouping.byWarp(h.store.hosts.value, peer.id, Placement.Active)
        assertEquals(listOf("first", "z", "b"), sections.flatMap { it.rows }.map { it.thread.id })
    }

    @Test
    fun retiredRemoteRowsDoNotUseUpLiveDesktopSlots() = runTest {
        val vm = live.copy(id = "vm")
        val rows = listOf(thread("x", position = 1), thread("y", position = 3))
        val sidebar =
            listOf("gone", "x", "middle", "y").mapIndexed { i, id ->
                SidebarThread(
                    id,
                    if (i % 2 == 0) vm.id else peer.id,
                    id,
                    Placement.Active,
                    i,
                    status = ThreadStatus.Idle,
                    unread = false,
                )
            }
        var desktop = owner.copy(threads = rows, sidebarThreads = sidebar)
        val remote =
            owner.copy(threads = listOf(thread("middle")), retiredTitles = mapOf("gone" to "Old"))
        val h =
            Harness(
                this,
                responder = { call ->
                    FakeHost.result(
                        call,
                        (if (call["host"]?.jsonPrimitive?.content == vm.id) remote else desktop)
                            .toJson(),
                    )
                },
            )
        h.store.start()
        h.socket.deliver(hosts(live, vm))
        runCurrent()
        desktop = desktop.copy(sidebarThreads = null)
        h.store.resync(peer.id)
        runCurrent()
        desktop = desktop.copy(threads = listOf(thread("x"), thread("y", position = 2)))
        h.store.resync(peer.id)
        runCurrent()
        val sections =
            ThreadGrouping.byWarp(
                h.store.hosts.value,
                placement = Placement.Active,
                preferredOrderingHost = peer.id,
            )
        assertEquals(listOf("x", "middle", "y"), sections.flatMap { it.rows }.map { it.thread.id })
        // A uniform renumbering doesn't move either thread past a different computer's rows.
        desktop =
            desktop.copy(threads = listOf(thread("x", position = 1), thread("y", position = 3)))
        h.store.resync(peer.id)
        runCurrent()
        val refreshed =
            ThreadGrouping.byWarp(
                h.store.hosts.value,
                placement = Placement.Active,
                preferredOrderingHost = peer.id,
            )
        assertEquals(listOf("x", "middle", "y"), refreshed.flatMap { it.rows }.map { it.thread.id })
    }

    @Test
    fun movingAWarpOverALiveProxyReplacesTheCachedOrder() = runTest {
        val rows =
            listOf(
                thread("a", warp = "one"),
                thread("b", position = 1, warp = "two"),
                thread("z", warp = "two", parent = "b", placement = Placement.Backlog)
                    .copy(delegation = "finished"),
                thread("y", position = 1, warp = "two", parent = "b", placement = Placement.Backlog)
                    .copy(delegation = "finished"),
            )
        val proxy =
            owner.copy(
                threads = rows,
                warps =
                    listOf(Warp("one", "One", 1), Warp("two", "Two", 2), Warp("three", "Three", 3)),
                capabilities = Capabilities(warpEdits = true, rootWarpMoves = true),
            )
        val sleeping =
            SidebarThread(
                "sleeping",
                "vm",
                "Sleeping",
                Placement.Active,
                0,
                status = ThreadStatus.Idle,
                unread = false,
            )
        val hidden = sleeping.copy(id = "hidden", warp = "one", position = 1)
        var data =
            proxy.copy(
                sidebarThreads =
                    listOf(sleeping, hidden) +
                        rows.map { row ->
                            SidebarThread(
                                row.id,
                                peer.id,
                                row.title,
                                row.placement,
                                row.position!! + 2,
                                row.warp,
                                parent = row.parent,
                                delegation = row.delegation,
                                status = row.status,
                                unread = false,
                            )
                        }
            )
        val vm =
            HostState(
                "vm",
                "VM",
                true,
                0,
                data.copy(threads = emptyList()),
                proxy.warps.orEmpty(),
                syncGeneration = 1,
            )
        val h = Harness(this, responder = { call -> FakeHost.result(call, data.toJson()) })
        fun warps() = ThreadGrouping.byWarp(h.store.hosts.value, peer.id).map { it.warpId }
        h.store.start()
        h.socket.deliver(hosts(live))
        runCurrent()
        // Moving Active must not affect children whose own positions are in Backlog.
        data = proxy.copy(threads = rows.reversed())
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("one", "two"), warps())
        assertTrue(h.store.act(peer.id, Action.MoveWarp("two", Placement.Active, "a")))
        assertEquals(listOf("two", "one"), warps())
        data =
            proxy.copy(
                threads =
                    rows.map {
                        if (it.placement == Placement.Active) it.copy(position = 1 - it.position!!)
                        else it
                    }
            )
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(listOf("two", "one"), warps())
        assertEquals(
            listOf("b", "z", "y"),
            ThreadGrouping.byWarp(h.store.hosts.value, peer.id).first().rows.map { it.thread.id },
        )
        val hosts = h.store.hosts.value + vm
        val preferred = hosts.first { it.hasSidebarOrder }.id
        assertEquals(peer.id, preferred)
        // The sleeping computer's row was absent when the move was accepted. Its slot stays first.
        val restored = ThreadGrouping.byWarp(hosts, preferredOrderingHost = preferred)
        assertEquals(listOf("two", "one"), restored.mapNotNull { it.warpId })
        assertEquals("sleeping", restored.first().rows.first().thread.id)
        assertEquals(listOf("hidden", "a"), restored.last().rows.map { it.thread.id })

        // Move past a new warp while its owner position read is still in flight.
        val c = thread("c", warp = "three", position = 2)
        h.socket.responder = { call ->
            if (call["call"]?.jsonPrimitive?.content == "snapshot") null
            else FakeHost.result(call, empty)
        }
        h.socket.deliver(
            FakeHost.event(
                buildJsonObject {
                    put("kind", "thread")
                    put("threadId", c.id)
                    put("thread", c.toJson())
                },
                peer.id,
            )
        )
        runCurrent()
        assertEquals(listOf("two", "one", "three"), warps())
        assertTrue(h.store.act(peer.id, Action.MoveWarp("one", Placement.Active, null)))
        val expected = listOf("two", "three", "one")
        assertEquals(expected, warps())
        data =
            data.copy(
                threads =
                    data.threads.map { if (it.id == "a") it.copy(position = 2) else it } +
                        c.copy(position = 1)
            )
        h.socket.responder = { call -> FakeHost.result(call, data.toJson()) }
        h.store.resync(peer.id)
        runCurrent()
        assertEquals(expected, warps())
        // The hidden member must not pull its warp back to the front on reconnect.
        val returned =
            ThreadGrouping.byWarp(h.store.hosts.value + vm, preferredOrderingHost = peer.id)
        assertEquals(expected, returned.mapNotNull { it.warpId })
        assertEquals(listOf("hidden", "a"), returned.last().rows.map { it.thread.id })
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
