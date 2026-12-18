package ai.river.pilot.kit

import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import kotlin.system.measureNanoTime
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put
import org.junit.Rule
import org.junit.rules.TemporaryFolder

/**
 * Strict semantic equivalence tests and JVM throughput benchmarks for Android sync/store/cache P0
 * optimizations (S1, S2, S3, S4).
 */
class SyncPerformanceEquivalenceTest {
    @get:Rule val temporary = TemporaryFolder()

    private class ScriptedRelay : RelayTransport {
        override val url: String = "wss://equiv.invalid/client"
        val incoming = Channel<RelayUpdate>(Channel.UNLIMITED)
        override val updates = incoming
        override val hostConnections: StateFlow<Map<String, ConnectionState>> =
            MutableStateFlow(emptyMap())
        override val openUpdate: RelayUpdate.State = RelayUpdate.State(ConnectionState.Open)

        var responder: (String, String, JsonElement) -> JsonElement = { _, _, _ ->
            JsonObject(emptyMap())
        }

        override suspend fun start() = Unit

        override suspend fun close() {
            incoming.close()
        }

        override suspend fun networkSwitched(): Boolean = false

        override suspend fun reconnectNow(fresh: Boolean): Boolean = false

        override suspend fun call(host: String, name: String, args: JsonElement): JsonElement =
            responder(host, name, args)
    }

    private fun makeHeavyItems(threadId: String, count: Int): List<Item> =
        (1..count).map { i ->
            if (i % 3 == 0) {
                Item(
                    id = "tool-$i",
                    seq = i.toLong(),
                    threadId = threadId,
                    kind = ItemKind.Tool,
                    text = "",
                    state = ItemState.Complete,
                    tool =
                        ToolCall(
                            name = "bash",
                            arguments =
                                buildJsonObject {
                                    put("command", "cargo test --workspace --filter item_$i")
                                    put("description", "Run verification batch $i across modules")
                                    put("cwd", "/Users/dev/workspace/apps/river-pilot")
                                },
                            output = "ok ".repeat(120),
                        ),
                )
            } else {
                Item(
                    id = "msg-$i",
                    seq = i.toLong(),
                    threadId = threadId,
                    kind = if (i % 2 == 0) ItemKind.Assistant else ItemKind.User,
                    text = "Message $i: " + "lorem ipsum dolor sit amet ".repeat(30),
                    state = ItemState.Complete,
                )
            }
        }

    // -------------------------------------------------------------------------
    // Shared UTF-8 byte-length equivalence
    // -------------------------------------------------------------------------

    @Test
    fun utf8ByteLengthMatchesToByteArrayAcrossValidAndSurrogateInputs() {
        val samples =
            listOf(
                "",
                "hello world 123",
                "café résumé naïve",
                "日本語テスト中文한국어",
                "🚀🔥👨‍👩‍👧‍👦🎉",
                "mixed ASCII + é + 中 + 🚀!",
                "unpaired high \uD83D end",
                "unpaired low \uDE00 end",
                "\uD83D",
                "\uDE00",
                "\uD83D\uD83D\uDE00",
                "\uDE00\uD83D",
            )
        for (sample in samples) {
            assertEquals(
                sample.toByteArray(Charsets.UTF_8).size,
                sample.utf8ByteLength(),
                "UTF-8 byte length mismatch for sample length=${sample.length}",
            )
        }
    }

    // -------------------------------------------------------------------------
    // S1 & S4: Incremental TranscriptState & TranscriptReducer equivalence
    // -------------------------------------------------------------------------

    @Test
    fun incrementalTranscriptStateMatchesFullBlocksAcrossAllRuntimeEvents() {
        val tid = "t-equiv"
        val initialItems =
            listOf(
                item(
                    "u1",
                    ItemKind.User,
                    ItemState.Complete,
                    seq = 1,
                    text = "Hello",
                    thread = tid,
                ),
                item(
                    "r1",
                    ItemKind.Reasoning,
                    ItemState.Running,
                    seq = 2,
                    text = "Thinking...",
                    thread = tid,
                ),
                Item(
                    id = "tool-1",
                    seq = 3,
                    threadId = tid,
                    kind = ItemKind.Tool,
                    text = "",
                    state = ItemState.Running,
                    tool = ToolCall("bash", buildJsonObject { put("cmd", "ls") }),
                ),
                Item(
                    id = "q1",
                    seq = 4,
                    threadId = tid,
                    kind = ItemKind.Question,
                    text = "",
                    state = ItemState.Pending,
                    request =
                        ItemRequest(
                            id = "req-q1",
                            question = true,
                            questions = listOf(Question("q1", "Pick one", listOf("A", "B"))),
                        ),
                ),
                item(
                    "alert-1",
                    ItemKind.System,
                    ItemState.Pending,
                    seq = 5,
                    text = "Open alert",
                    thread = tid,
                ),
                item(
                    "a1",
                    ItemKind.Assistant,
                    ItemState.Running,
                    seq = 6,
                    text = "First",
                    thread = tid,
                ),
            )

        val resolvedAnswer = Answer(selected = listOf("A"), text = "")
        val resolvedQuestion =
            Item(
                id = "q1",
                seq = 4,
                threadId = tid,
                kind = ItemKind.Question,
                text = "",
                state = ItemState.Resolved,
                request =
                    ItemRequest(
                        id = "req-q1",
                        question = true,
                        questions =
                            listOf(
                                Question(
                                    "q1",
                                    "Pick one",
                                    listOf("A", "B"),
                                    answer = resolvedAnswer,
                                )
                            ),
                    ),
            )
        val answerReply =
            Item(
                id = "ans-1",
                seq = 7,
                threadId = tid,
                kind = ItemKind.User,
                text = "A",
                state = ItemState.Complete,
                answerTo = "q1",
                message =
                    ItemMessage(
                        type = "answer",
                        question = "q1",
                        questions =
                            listOf(
                                Question(
                                    "q1",
                                    "Pick one",
                                    listOf("A", "B"),
                                    answer = resolvedAnswer,
                                )
                            ),
                    ),
            )

        val events =
            listOf(
                // Streaming text updates on assistant tail
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "a1",
                            ItemKind.Assistant,
                            ItemState.Running,
                            text = "First delta",
                            thread = tid,
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "a1",
                            ItemKind.Assistant,
                            ItemState.Complete,
                            text = "First delta done",
                            thread = tid,
                        ),
                ),
                // Reply marker on final assistant message
                RuntimeEvent(kind = "reply", threadId = tid, human = true, itemId = "a1"),
                // Background assistant prose (folds into Work)
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "bg-a",
                            ItemKind.Assistant,
                            ItemState.Running,
                            text = "bg",
                            display = "background",
                            thread = tid,
                        ),
                ),
                // New running tool appended into same Work block
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        Item(
                            id = "tool-2",
                            threadId = tid,
                            kind = ItemKind.Tool,
                            text = "",
                            state = ItemState.Running,
                            tool = ToolCall("read", buildJsonObject { put("path", "a.kt") }),
                        ),
                ),
                // Complete one of two running items in work block (work stays running)
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "bg-a",
                            ItemKind.Assistant,
                            ItemState.Complete,
                            text = "bg done",
                            display = "background",
                            thread = tid,
                        ),
                ),
                // Complete second tool in work block (work flips running -> false)
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        Item(
                            id = "tool-2",
                            threadId = tid,
                            kind = ItemKind.Tool,
                            text = "",
                            state = ItemState.Complete,
                            tool =
                                ToolCall(
                                    "read",
                                    buildJsonObject { put("path", "a.kt") },
                                    output = "done",
                                ),
                        ),
                ),
                // Complete earlier tool-1 while r1 is still running
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        Item(
                            id = "tool-1",
                            seq = 3,
                            threadId = tid,
                            kind = ItemKind.Tool,
                            text = "",
                            state = ItemState.Complete,
                            tool =
                                ToolCall(
                                    "bash",
                                    buildJsonObject { put("cmd", "ls") },
                                    output = "ok",
                                ),
                        ),
                ),
                // Complete r1 -> earlier work block flips running -> false
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "r1",
                            ItemKind.Reasoning,
                            ItemState.Complete,
                            seq = 2,
                            text = "Thought",
                            thread = tid,
                        ),
                ),
                // Alert update while still open, then resolved (changes isOpenAlert!)
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "alert-1",
                            ItemKind.System,
                            ItemState.Pending,
                            seq = 5,
                            text = "Updated alert",
                            thread = tid,
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "alert-1",
                            ItemKind.System,
                            ItemState.Resolved,
                            seq = 5,
                            text = "Updated alert",
                            thread = tid,
                        ),
                ),
                // Notification item appended
                RuntimeEvent(
                    kind = "notification",
                    threadId = tid,
                    item =
                        item(
                            "notif-1",
                            ItemKind.Assistant,
                            ItemState.Complete,
                            text = "Heads up",
                            notification = true,
                            thread = tid,
                        ),
                ),
                // Answer reply followed by resolved question card (tests reply suppression!)
                RuntimeEvent(kind = "item", threadId = tid, item = answerReply),
                RuntimeEvent(kind = "item", threadId = tid, item = resolvedQuestion),
                // Error and Compaction items
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "err-1",
                            ItemKind.Error,
                            ItemState.Complete,
                            text = "Boom",
                            thread = tid,
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "cmp-1",
                            ItemKind.Compaction,
                            ItemState.Complete,
                            text = "Compacted",
                            thread = tid,
                        ),
                ),
                // Pending approval followed by turn end
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "ap-1",
                            ItemKind.Approval,
                            ItemState.Pending,
                            text = "Approve?",
                            thread = tid,
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = tid,
                    item =
                        item(
                            "a2",
                            ItemKind.Assistant,
                            ItemState.Running,
                            text = "Streaming",
                            thread = tid,
                        ),
                ),
                RuntimeEvent(kind = "status", threadId = tid, status = ThreadStatus.Idle),
                // Retry discarding a2
                RuntimeEvent(kind = "retry", threadId = tid, discarded = listOf("a2")),
                // Non-item metadata events
                RuntimeEvent(
                    kind = "tools",
                    threadId = tid,
                    running = listOf("tool-x"),
                    waiting = true,
                ),
                RuntimeEvent(kind = "compacting", threadId = tid, compacting = true),
                // Thread deletion
                RuntimeEvent(kind = "threadDeleted", threadId = tid, deleted = true),
            )

        // Independent reference copy of the original pre-optimization reducer so equivalence
        // does not compare TranscriptReducer.applyDetailed against itself.
        fun baselineApply(items: List<Item>, event: RuntimeEvent): List<Item> {
            if (event.kind == "threadDeleted") return emptyList()
            val discarded = event.discarded
            if (event.kind == "retry" && !discarded.isNullOrEmpty()) {
                val gone = discarded.toSet()
                return items.filterNot { it.id in gone }
            }
            val incoming = event.item
            if ((event.kind == "item" || event.kind == "notification") && incoming != null) {
                val index = items.indexOfFirst { it.id == incoming.id }
                if (index >= 0) {
                    val merged = TranscriptReducer.mergeItem(items[index], incoming)
                    if (merged == items[index]) return items
                    if (merged.seq == items[index].seq)
                        return items.toMutableList().also { it[index] = merged }
                }
                return TranscriptReducer.merge(items, listOf(incoming))
            }
            if (event.kind == "reply" && event.human == true && event.itemId != null) {
                val index = items.indexOfFirst { it.id == event.itemId }
                if (index < 0 || items[index].reply == true) return items
                return items.toMutableList().also { it[index] = items[index].copy(reply = true) }
            }
            val fresh = event.items
            val settled =
                if (fresh != null && (event.kind == "thread" || event.status != null)) {
                    val loaded = items.mapTo(HashSet()) { it.id }
                    TranscriptReducer.merge(items, fresh.filter { it.id in loaded })
                } else {
                    items
                }
            if (event.kind != "thread" && event.status?.endsTurn == true)
                return settled.map(::endTurn)
            return settled
        }

        var incremental = TranscriptState(loaded = true).withItems(initialItems)
        // Force initial entries computation so incremental paths execute
        assertEquals(TranscriptEntry.blocks(initialItems), incremental.entries)
        var referenceItems = initialItems

        for ((step, event) in events.withIndex()) {
            val applied = TranscriptReducer.applyDetailed(incremental.items, event)
            incremental =
                when (applied) {
                    TranscriptReducer.ApplyResult.Unchanged -> incremental
                    is TranscriptReducer.ApplyResult.Replaced ->
                        incremental.withReplacedItem(
                            applied.index,
                            applied.oldItem,
                            applied.newItem,
                            applied.items,
                        )
                    is TranscriptReducer.ApplyResult.Appended ->
                        incremental.withAppendedItem(applied.newItem, applied.items)
                    is TranscriptReducer.ApplyResult.Full -> incremental.withItems(applied.items)
                }
            referenceItems = baselineApply(referenceItems, event)
            val reference = TranscriptState(loaded = true).withItems(referenceItems)

            assertEquals(
                referenceItems,
                incremental.items,
                "items mismatch at step $step (${event.kind})",
            )
            assertEquals(
                TranscriptEntry.blocks(referenceItems),
                incremental.entries,
                "entries mismatch at step $step (${event.kind})",
            )
            assertEquals(
                reference,
                incremental,
                "TranscriptState mismatch at step $step (${event.kind})",
            )
        }
    }

    @Test
    fun batchedEvictionOverByteLimitAndSoftDeletionNeverRecurseOrResurrect() = runTest {
        val relay = ScriptedRelay()
        val dispatcher = StandardTestDispatcher(testScheduler)
        val store = ThreadStore(relay, backgroundScope, dispatcher, prefetchLimit = 2)
        val threads =
            listOf(
                thread("big-bg", status = ThreadStatus.Running, position = 0),
                thread("soft-del", status = ThreadStatus.Running, position = 1),
            )
        val snapshot =
            Fixtures.legacySnapshot()
                .copy(threads = threads, items = emptyList(), queued = emptyList())
        relay.responder = { _, call, args ->
            when (call) {
                "snapshot" -> snapshot.toJson()
                "transcript_page" -> {
                    val tid = (args as JsonObject).getValue("threadId").jsonPrimitive.content
                    TranscriptPage(
                            tid,
                            listOf(
                                item("u-$tid", ItemKind.User, seq = 1, text = "hi", thread = tid)
                            ),
                        )
                        .toJson()
                }
                else -> JsonObject(emptyMap())
            }
        }
        store.start()
        relay.incoming.trySend(relay.openUpdate)
        relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()
        assertNotNull(store.transcripts.value[ThreadKey(Fixtures.MAC, "big-bg")])
        assertNotNull(store.transcripts.value[ThreadKey(Fixtures.MAC, "soft-del")])

        // 1. A single closed thread crossing the 8 MiB limit followed by a terminal status in the
        // same batch must evict cleanly without recursion or stack overflow.
        val hugeText = "x".repeat(8 * 1024 * 1024 + 4096)
        relay.incoming.trySend(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "item",
                            threadId = "big-bg",
                            item =
                                item(
                                    "huge",
                                    ItemKind.Assistant,
                                    ItemState.Running,
                                    text = hugeText,
                                    thread = "big-bg",
                                ),
                        )
                    )
            }
        )
        relay.incoming.trySend(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "status",
                            threadId = "big-bg",
                            status = ThreadStatus.Idle,
                        )
                    )
            }
        )
        runCurrent()
        assertNull(
            store.transcripts.value[ThreadKey(Fixtures.MAC, "big-bg")],
            "oversized closed thread must stay evicted after mid-batch flush",
        )

        // 2. Soft deletion (deleted = false) followed by an item event in the same batch must not
        // resurrect it. Reload soft-del first so this assertion is never vacuous after big-bg's
        // eviction.
        val softKey = ThreadKey(Fixtures.MAC, "soft-del")
        store.ensureTranscript(softKey)
        runCurrent()
        assertNotNull(
            store.transcripts.value[softKey],
            "soft-del must be present before soft deletion",
        )
        store.releaseTranscript(softKey)
        assertNotNull(
            store.transcripts.value[softKey],
            "soft-del must remain cached before soft deletion",
        )

        relay.incoming.trySend(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(kind = "threadDeleted", threadId = "soft-del", deleted = false)
                    )
            }
        )
        relay.incoming.trySend(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "item",
                            threadId = "soft-del",
                            item =
                                item(
                                    "late",
                                    ItemKind.Assistant,
                                    ItemState.Running,
                                    text = "ghost",
                                    thread = "soft-del",
                                ),
                        )
                    )
            }
        )
        runCurrent()
        assertNull(
            store.transcripts.value[softKey],
            "soft-deleted transcript must not resurrect on a follow-up item in the same batch",
        )
    }

    @Test
    fun predecodedProductionEventsReachThreadStoreWithoutMaterializingLazyPayload() = runTest {
        val harness = Harness(this, prefetchLimit = 0)
        val store = harness.store
        val key = ThreadKey(Fixtures.MAC, Fixtures.SHIP)
        harness.connect(this)
        store.ensureTranscript(key)
        runCurrent()

        val rawItemFrame =
            """{"type":"event","host":"${Fixtures.MAC}","event":"river-pilot-event","payload":{"kind":"item","threadId":"${Fixtures.SHIP}","item":{"id":"lazy-a1","threadId":"${Fixtures.SHIP}","kind":"assistant","state":"running","text":"Zero DOM on main"}}}"""
        val rawWarpsFrame =
            """{"type":"event","host":"${Fixtures.MAC}","event":"river-pilot-warps","payload":[{"id":"w-lazy","name":"Lazy Warp","color":0}]}"""
        val rawRepoFrame =
            """{"type":"event","host":"${Fixtures.MAC}","event":"river-pilot-repo-urls","payload":{"${Fixtures.SHIP}":"https://github.com/org/lazy"}}"""

        for (raw in listOf(rawItemFrame, rawWarpsFrame, rawRepoFrame)) {
            val parsed = RelayToClient.parse(raw) as RelayToClient.Event
            assertFalse(
                parsed.hasMaterializedPayload,
                "RelayToClient.parse must not materialize JsonElement DOM",
            )
            val update = parsed.toUpdate()
            assertFalse(
                update.hasMaterializedPayload,
                "toUpdate() must not materialize JsonElement DOM",
            )
            store.apply(update)
            assertFalse(
                update.hasMaterializedPayload,
                "ThreadStore.apply() must not materialize lazy payload for predecoded frames",
            )
        }

        assertTrue(
            store.transcript(key).items.any { it.id == "lazy-a1" && it.text == "Zero DOM on main" }
        )
        assertEquals(listOf("Lazy Warp"), store.host(Fixtures.MAC)?.warps?.map { it.name })
        assertEquals(
            "https://github.com/org/lazy",
            store.host(Fixtures.MAC)?.repoUrls?.get(Fixtures.SHIP),
        )
    }

    @Test
    fun transcriptStateCopyPreservesLazinessAndDerivedEntriesEquality() {
        val items = listOf(item("u1", ItemKind.User, seq = 1, text = "hello", thread = "t"))
        val state = TranscriptState(loaded = true).withItems(items)
        assertFalse(state.hasComputedEntries)
        val copied = state.copy(loading = true)
        assertFalse(copied.hasComputedEntries, "copy with same items must not force lazy entries")
        assertEquals(TranscriptEntry.blocks(items), copied.entries)
        assertTrue(copied.hasComputedEntries)
        assertEquals(copied.copy(loading = false), state)
    }

    @Test
    fun closedPrefetchedThreadsStayLazyAndKeepExactIncrementalCachedBytes() = runTest {
        val relay = ScriptedRelay()
        val dispatcher = StandardTestDispatcher(testScheduler)
        val store = ThreadStore(relay, backgroundScope, dispatcher, prefetchLimit = 4)
        val threads = (1..4).map { thread("bg-$it", status = ThreadStatus.Running, position = it) }
        val snapshot =
            Fixtures.legacySnapshot()
                .copy(threads = threads, items = emptyList(), queued = emptyList())
        val pages =
            threads.associate { t -> t.id to TranscriptPage(t.id, makeHeavyItems(t.id, 40)) }
        relay.responder = { _, call, args ->
            when (call) {
                "snapshot" -> snapshot.toJson()
                "transcript_page" -> {
                    val tid = (args as JsonObject).getValue("threadId").jsonPrimitive.content
                    pages.getValue(tid).toJson()
                }
                else -> JsonObject(emptyMap())
            }
        }
        store.start()
        relay.incoming.trySend(relay.openUpdate)
        relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()

        for (i in 1..4) {
            val key = ThreadKey(Fixtures.MAC, "bg-$i")
            val state = store.transcript(key)
            assertFalse(
                state.hasComputedEntries,
                "prefetched closed thread $key must not compute blocks eagerly",
            )
            assertEquals(ThreadStore.itemCacheCost(state.items), store.cachedBytesFor(key))
        }

        // Append, replace (ASCII + UTF-8 + tool JSON args), retry/truncate, and verify exact
        // cachedBytes every time.
        val target = ThreadKey(Fixtures.MAC, "bg-1")
        val deltas =
            listOf(
                RuntimeEvent(
                    kind = "item",
                    threadId = "bg-1",
                    item =
                        item(
                            "s1",
                            ItemKind.Assistant,
                            ItemState.Running,
                            text = "Hello",
                            thread = "bg-1",
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = "bg-1",
                    item =
                        item(
                            "s1",
                            ItemKind.Assistant,
                            ItemState.Running,
                            text = "Hello 🚀 日本語 café",
                            thread = "bg-1",
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = "bg-1",
                    item =
                        Item(
                            id = "t-live",
                            threadId = "bg-1",
                            kind = ItemKind.Tool,
                            text = "",
                            state = ItemState.Running,
                            tool = ToolCall("bash", buildJsonObject { put("cmd", "echo 🌊") }),
                        ),
                ),
                RuntimeEvent(
                    kind = "item",
                    threadId = "bg-1",
                    item =
                        Item(
                            id = "t-live",
                            threadId = "bg-1",
                            kind = ItemKind.Tool,
                            text = "",
                            state = ItemState.Complete,
                            tool =
                                ToolCall(
                                    "bash",
                                    buildJsonObject { put("cmd", "echo 🌊") },
                                    output = "output ".repeat(50),
                                ),
                        ),
                ),
                RuntimeEvent(kind = "retry", threadId = "bg-1", discarded = listOf("s1")),
            )

        for ((idx, event) in deltas.withIndex()) {
            store.apply(
                RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                    it.decoded = DecodedPayload.Event(event)
                }
            )
            val state = store.transcript(target)
            assertFalse(
                state.hasComputedEntries,
                "closed thread computed entries prematurely at step $idx",
            )
            assertEquals(
                ThreadStore.itemCacheCost(state.items),
                store.cachedBytesFor(target),
                "incremental cachedBytes diverged from sumOf(::cacheCost) at step $idx",
            )
        }

        // Opening the thread computes entries lazily and matches full blocks.
        store.ensureTranscript(target)
        val opened = store.transcript(target)
        assertEquals(TranscriptEntry.blocks(opened.items), opened.entries)
        assertTrue(opened.hasComputedEntries)
    }

    // -------------------------------------------------------------------------
    // S2: Single-pass frame parsing equivalence across ALL shared fixtures
    // -------------------------------------------------------------------------

    @Test
    fun singlePassFrameParserMatchesLegacyJsonElementParserAcrossAllFixtures() {
        val iosFixturesDir = File(System.getProperty("riverPilot.fixtures"))
        val syncFixturesDir = File(System.getProperty("riverPilot.syncFixtures"))

        // 1. All single-frame fixtures in apps/ios/Fixtures
        val singleFrameFiles =
            listOf(
                "relay_hosts.json",
                "result_error.json",
                "result_snapshot.json",
                "result_transcript_page.json",
            )
        for (name in singleFrameFiles) {
            val raw = File(iosFixturesDir, name).readText()
            val expected = RelayToClient.from(RiverPilotJson.parseToJsonElement(raw))
            val actual = RelayToClient.parse(raw)
            assertEquals(expected, actual, "Single-pass parse mismatch for $name")
        }

        // 2. All array-of-event fixtures in apps/ios/Fixtures
        val eventArrayFiles = listOf("events.json", "sidebar_events.json")
        for (name in eventArrayFiles) {
            val array =
                RiverPilotJson.parseToJsonElement(File(iosFixturesDir, name).readText()).jsonArray
            for ((idx, elem) in array.withIndex()) {
                val raw = elem.toString()
                val expected = RelayToClient.from(elem) as RelayToClient.Event
                val actual = RelayToClient.parse(raw) as RelayToClient.Event
                assertEquals(expected.host, actual.host, "$name[$idx] host")
                assertEquals(expected.event, actual.event, "$name[$idx] event")
                when (expected.event) {
                    "river-pilot-event" -> {
                        val decoded = actual.decoded as? DecodedPayload.Event
                        assertNotNull(decoded, "$name[$idx] should be pre-decoded directly")
                        assertEquals(
                            expected.payload.decode<RuntimeEvent>(),
                            decoded.event,
                            "$name[$idx] RuntimeEvent",
                        )
                    }
                    "river-pilot-warps" -> {
                        val decoded = actual.decoded as? DecodedPayload.Warps
                        assertNotNull(decoded, "$name[$idx] warps should be pre-decoded directly")
                        assertEquals(
                            expected.payload.decode<List<Warp>>(),
                            decoded.warps,
                            "$name[$idx] Warps",
                        )
                    }
                    "river-pilot-repo-urls" -> {
                        val decoded = actual.decoded as? DecodedPayload.RepoUrls
                        assertNotNull(
                            decoded,
                            "$name[$idx] repoUrls should be pre-decoded directly",
                        )
                        assertEquals(
                            expected.payload.decode<Map<String, String>>(),
                            decoded.urls,
                            "$name[$idx] RepoUrls",
                        )
                    }
                }
                // Lazy .payload must still match exact original JsonElement (including unknown
                // keys)
                assertEquals(expected.payload, actual.payload, "$name[$idx] lazy payload")
                assertEquals(expected, actual, "$name[$idx] equals")
            }
        }

        // 3. Every fixture in crates/sync/fixtures wrapped in a RelayToClient result frame
        val syncFiles =
            syncFixturesDir
                .listFiles()
                .orEmpty()
                .filter { it.isFile && it.name.endsWith(".json") }
                .sorted()
        assertTrue(syncFiles.isNotEmpty(), "Expected sync fixture files in $syncFixturesDir")
        for ((idx, file) in syncFiles.withIndex()) {
            val body = file.readText().trim()
            val frameText =
                """{"type":"result","host":"${Fixtures.MAC}","id":${idx + 1},"result":$body}"""
            val expected = RelayToClient.from(RiverPilotJson.parseToJsonElement(frameText))
            val actual = RelayToClient.parse(frameText)
            assertEquals(expected, actual, "Sync fixture result frame mismatch for ${file.name}")
        }

        // 4. Out-of-order keys (payload before event, type last), unknown keys, escaped strings,
        // schema fallback, bad JSON
        val reversedKeys =
            """{"payload":{"kind":"status","threadId":"t1","status":"idle"},"extra":[1,{"k":"v"}],"event":"river-pilot-event","host":"h1","type":"event"}"""
        val expectedReversed =
            RelayToClient.from(RiverPilotJson.parseToJsonElement(reversedKeys))
                as RelayToClient.Event
        val actualReversed = RelayToClient.parse(reversedKeys) as RelayToClient.Event
        assertEquals(expectedReversed, actualReversed)

        val repoUrlsFrame =
            """{"type":"event","host":"h1","event":"river-pilot-repo-urls","payload":{"t1":"https://github.com/org/repo"}}"""
        val parsedRepoUrls = RelayToClient.parse(repoUrlsFrame) as RelayToClient.Event
        assertEquals(
            DecodedPayload.RepoUrls(mapOf("t1" to "https://github.com/org/repo")),
            parsedRepoUrls.decoded,
        )

        val schemaMismatchEvent =
            """{"type":"event","host":"h1","event":"river-pilot-event","payload":{"unexpected":123}}"""
        val parsedMismatch = RelayToClient.parse(schemaMismatchEvent) as RelayToClient.Event
        assertNull(parsedMismatch.decoded)
        assertEquals(
            RelayToClient.from(RiverPilotJson.parseToJsonElement(schemaMismatchEvent)),
            parsedMismatch,
        )

        val escapedError =
            """{"type":"error","host":"h1","id":7,"error":"line1\n\"quoted\" \u2713"}"""
        assertEquals(
            RelayToClient.from(RiverPilotJson.parseToJsonElement(escapedError)),
            RelayToClient.parse(escapedError),
        )

        assertFails { RelayToClient.parse("""{"type":"event","host":"h1","event":"x"}""") }
        assertFails { RelayToClient.parse("""{"type":123,"host":"h1"}""") }
        assertFails { RelayToClient.parse("""{"type":"unknown"}""") }
        assertFails { RelayToClient.parse("{bad json") }

        // 5. ClientCall.encodeToJsonString() produces identical JsonObject to ClientCall.json
        val call =
            ClientCall(
                Fixtures.MAC,
                42L,
                "act",
                buildJsonObject { put("text", "hi \"there\"\n🚀") },
            )
        assertEquals(
            call.json,
            RiverPilotJson.parseToJsonElement(call.encodeToJsonString()).jsonObject,
        )
    }

    // -------------------------------------------------------------------------
    // S2: MultiRelay per-slot dispatcher isolation & strict per-host FIFO order
    // -------------------------------------------------------------------------

    @Test
    fun multiRelayPerSlotDispatchersIsolateHostsAndPreserveStrictPerHostFifoOrder() = runBlocking {
        val epA =
            RiverPilotAddress.Iroh(
                "a".repeat(64),
                listOf("https://relay.example/"),
                Lookup.Public,
                listOf("192.0.2.1:7842"),
            )
        val epB =
            RiverPilotAddress.Iroh(
                "b".repeat(64),
                listOf("https://relay.example/"),
                Lookup.Public,
                listOf("192.0.2.2:7842"),
            )
        val pairingA = DirectPairing(null, epA, "host-a", "Host A", "dev-a")
        val pairingB = DirectPairing(null, epB, "host-b", "Host B", "dev-b")

        val blockHostA = CompletableDeferred<Unit>()
        val hostAReceivedFirst = CompletableDeferred<Unit>()

        class ControlledConn(
            private val hostId: String,
            private val blockOnFirstEvent: Boolean = false,
        ) : WebSocketConnection {
            val incoming = Channel<String>(Channel.UNLIMITED)
            override val keepsItselfAlive: Boolean = true

            override suspend fun send(text: String) {
                val obj = RiverPilotJson.parseToJsonElement(text).jsonObject
                val id = obj["id"]?.jsonPrimitive?.long ?: return
                incoming.trySend(
                    """{"type":"result","host":"$hostId","id":$id,"result":{"ok":true}}"""
                )
            }

            override suspend fun receive(): String {
                val frame =
                    incoming.receiveCatching().getOrNull() ?: throw java.io.IOException("closed")
                // Subscription replies can precede the initial hosts frame. Stall only the
                // first event, never the host advertisement needed to start the test.
                if (
                    blockOnFirstEvent &&
                        !hostAReceivedFirst.isCompleted &&
                        RiverPilotJson.parseToJsonElement(frame).jsonObject["type"] ==
                            JsonPrimitive("event")
                ) {
                    hostAReceivedFirst.complete(Unit)
                    blockHostA.await()
                }
                return frame
            }

            override suspend fun ping() = Unit

            override fun close() {
                incoming.close()
            }
        }

        val connA = ControlledConn("host-a", blockOnFirstEvent = true)
        val connB = ControlledConn("host-b")
        val slotDispatchersCreated = AtomicInteger(0)

        val relay =
            MultiRelay(
                url = "wss://river-pilot.invalid/client",
                initialPairings = listOf(pairingA, pairingB),
                routes = { addr ->
                    object : DirectRoute {
                        override val hasConnectDeadline = false

                        override suspend fun admit(
                            request: RelayRequest,
                            claim: PairingClaim?,
                            confirm: (digits: String) -> Unit,
                        ): Admission =
                            when (addr) {
                                epA -> Admission(connA, pairingA)
                                epB -> Admission(connB, pairingB)
                                else -> error("unexpected $addr")
                            }
                    }
                },
                dispatcher = Dispatchers.Default.limitedParallelism(1),
                timing =
                    RelayTiming(
                        connectTimeout = 2_000,
                        firstBackoff = 50,
                        maxBackoff = 100,
                        pingEvery = 60_000,
                        pongTimeout = 10_000,
                    ),
                slotDispatcherFactory = {
                    slotDispatchersCreated.incrementAndGet()
                    Dispatchers.Default.limitedParallelism(1)
                },
            )
        try {
            assertEquals(
                2,
                slotDispatchersCreated.get(),
                "each paired host slot must get its own isolated dispatcher",
            )
            relay.start()
            connA.incoming.trySend(
                """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
            )
            connB.incoming.trySend(
                """{"type":"hosts","hosts":[{"id":"host-b","name":"Host B","protocol":1,"version":"1.0"}]}"""
            )

            withTimeout(5_000) {
                while (true) {
                    val u = relay.updates.receive()
                    if (
                        u is RelayUpdate.Hosts &&
                            u.hosts.map { it.id }.toSet() == setOf("host-a", "host-b")
                    )
                        break
                }
            }

            // Stall host-a's reader, and confirm host-b still serves RPCs and delivers 100 ordered
            // events.
            connA.incoming.trySend(
                """{"type":"event","host":"host-a","event":"custom","payload":{"seq":0}}"""
            )
            withTimeout(5_000) { hostAReceivedFirst.await() }

            val bReply = withTimeout(5_000) { relay.call("host-b", "ping", JsonObject(emptyMap())) }
            assertEquals(JsonPrimitive(true), bReply.jsonObject["ok"])

            val countPerHost = 100
            repeat(countPerHost) { i ->
                connB.incoming.trySend(
                    """{"type":"event","host":"host-b","event":"custom","payload":{"seq":$i}}"""
                )
            }
            val seenB = ArrayList<Int>(countPerHost)
            withTimeout(5_000) {
                while (seenB.size < countPerHost) {
                    val u = relay.updates.receive()
                    if (u is RelayUpdate.Event && u.host == "host-b") {
                        seenB.add(
                            u.payload.jsonObject.getValue("seq").jsonPrimitive.content.toInt()
                        )
                    }
                }
            }
            assertEquals(
                (0 until countPerHost).toList(),
                seenB,
                "host-b events must preserve strict FIFO order while host-a is stalled",
            )

            // Unblock host-a and verify its 100 events also arrive in strict FIFO order.
            for (i in 1 until countPerHost) {
                connA.incoming.trySend(
                    """{"type":"event","host":"host-a","event":"custom","payload":{"seq":$i}}"""
                )
            }
            blockHostA.complete(Unit)
            val seenA = ArrayList<Int>(countPerHost)
            withTimeout(5_000) {
                while (seenA.size < countPerHost) {
                    val u = relay.updates.receive()
                    if (u is RelayUpdate.Event && u.host == "host-a") {
                        seenA.add(
                            u.payload.jsonObject.getValue("seq").jsonPrimitive.content.toInt()
                        )
                    }
                }
            }
            assertEquals(
                (0 until countPerHost).toList(),
                seenA,
                "host-a events must preserve strict FIFO order",
            )
        } finally {
            blockHostA.complete(Unit)
            relay.close()
        }
    }

    // -------------------------------------------------------------------------
    // S3: Disk cache I/O dispatcher isolation, streaming debounce, flush on idle/background
    // -------------------------------------------------------------------------

    @Test
    fun cacheWritesRunOnIoDispatcherDebounceDuringStreamingAndFlushOnBackgroundOrTurnEnd() =
        runTest {
            val dir = temporary.newFolder()
            val ioDispatches = AtomicInteger(0)
            val baseDispatcher = StandardTestDispatcher(testScheduler)
            val countingIo =
                object : CoroutineDispatcher() {
                    override fun dispatch(
                        context: kotlin.coroutines.CoroutineContext,
                        block: Runnable,
                    ) {
                        ioDispatches.incrementAndGet()
                        baseDispatcher.dispatch(context, block)
                    }
                }

            val relay = ScriptedRelay()
            val key = ThreadKey(Fixtures.MAC, Fixtures.SHIP)
            val snapshot = Fixtures.legacySnapshot()
            val page = Fixtures.transcriptPage()
            relay.responder = { _, call, _ ->
                when (call) {
                    "snapshot" -> snapshot.toJson()
                    "transcript_page" -> page.toJson()
                    else -> JsonObject(emptyMap())
                }
            }
            val store =
                ThreadStore(
                    relay = relay,
                    scope = backgroundScope,
                    work = baseDispatcher,
                    storageDirectory = dir,
                    io = countingIo,
                )
            store.start()
            relay.incoming.trySend(relay.openUpdate)
            relay.incoming.trySend(
                RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0")))
            )
            runCurrent()
            store.ensureTranscript(key)
            runCurrent()

            // Initial snapshot + transcript open persists within IDLE_CACHE_DEBOUNCE_MS (500 ms) on
            // io dispatcher.
            advanceTimeBy(ThreadStore.IDLE_CACHE_DEBOUNCE_MS + 1)
            runCurrent()
            val afterInitialIo = ioDispatches.get()
            assertTrue(afterInitialIo > 0, "disk cache I/O must dispatch onto io dispatcher")

            // Streaming delta debounces to STREAMING_CACHE_DEBOUNCE_MS (2,500 ms) — NOT written at
            // 600 ms!
            val stream1 =
                RuntimeEvent(
                    kind = "item",
                    threadId = Fixtures.SHIP,
                    item =
                        item(
                            "live-1",
                            ItemKind.Assistant,
                            ItemState.Running,
                            text = "Streaming chunk 1",
                            thread = Fixtures.SHIP,
                        ),
                )
            store.apply(
                RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                    it.decoded = DecodedPayload.Event(stream1)
                }
            )
            advanceTimeBy(600)
            runCurrent()
            val midStreamCache = PhoneStorage(dir, relay.url).readCache().transcripts[key]
            assertFalse(
                midStreamCache?.items?.any { it.id == "live-1" } == true,
                "streaming update must be debounced beyond 500 ms",
            )

            // Calling flushCache() (as AppModel.backgrounded() does) flushes immediately!
            store.flushCache()
            runCurrent()
            val afterBackgroundFlush = PhoneStorage(dir, relay.url).readCache().transcripts[key]
            assertTrue(
                afterBackgroundFlush?.items?.any {
                    it.id == "live-1" && it.text == "Streaming chunk 1"
                } == true,
                "flushCache() must persist dirty conversation immediately",
            )

            // Another streaming delta followed by turn-end status flushes immediately without
            // waiting 2,500 ms!
            val stream2 =
                RuntimeEvent(
                    kind = "item",
                    threadId = Fixtures.SHIP,
                    item =
                        item(
                            "live-1",
                            ItemKind.Assistant,
                            ItemState.Complete,
                            text = "Final reply",
                            thread = Fixtures.SHIP,
                        ),
                )
            val turnEnd =
                RuntimeEvent(kind = "status", threadId = Fixtures.SHIP, status = ThreadStatus.Idle)
            store.apply(
                RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                    it.decoded = DecodedPayload.Event(stream2)
                }
            )
            store.apply(
                RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                    it.decoded = DecodedPayload.Event(turnEnd)
                }
            )
            runCurrent()
            val afterTurnEnd = PhoneStorage(dir, relay.url).readCache().transcripts[key]
            assertTrue(
                afterTurnEnd?.items?.any { it.id == "live-1" && it.text == "Final reply" } == true,
                "turn-end status must flush cached conversation promptly",
            )
            assertTrue(ioDispatches.get() > afterInitialIo)
        }

    @Test
    fun conversationCacheUsesCanonicalRollbackSafeFilenameForUpdatesAndDeletions() {
        val dir = temporary.newFolder()
        val relay = "wss://rollback.invalid/client"
        val storage = PhoneStorage(dir, relay)
        val keyA = ThreadKey("host-a", "t1")
        val keyB = ThreadKey("host-b", "t2")
        storage.saveConversation(
            keyA,
            TranscriptState(loaded = true)
                .withItems(listOf(item("m1", text = "from new build", seq = 1, thread = "t1"))),
        )
        storage.saveConversation(
            keyB,
            TranscriptState(loaded = true)
                .withItems(listOf(item("m2", text = "from B", seq = 1, thread = "t2"))),
        )

        // Verify the exact legacy canonical filename is used so an older build on rollback updates
        // and deletes the same file in-place without leaving duplicate or resurrected files.
        val relayDir = File(dir, java.util.UUID.nameUUIDFromBytes(relay.toByteArray()).toString())
        val threadsDir = File(relayDir, "threads")
        val canonicalA =
            File(
                threadsDir,
                java.util.UUID.nameUUIDFromBytes("host-a\u0000t1".toByteArray()).toString(),
            )
        assertTrue(canonicalA.isFile, "must write to legacy canonical filename for rollback safety")
        assertEquals(2, threadsDir.listFiles()!!.count { it.isFile && !it.name.endsWith(".tmp") })

        // Simulate rollback build updating the canonical file in place -> restart reads the update.
        canonicalA.writeText(
            """{"host":"host-a","thread":"t1","before":null,"items":[{"id":"m-old-update","seq":2,"threadId":"t1","kind":"assistant","text":"updated after rollback","state":"complete"}]}"""
        )
        assertEquals(
            "m-old-update",
            PhoneStorage(dir, relay).readCache().transcripts.getValue(keyA).items.single().id,
        )

        // Simulate rollback build deleting the canonical file -> restart does not resurrect it.
        assertTrue(canonicalA.delete())
        assertEquals(setOf(keyB), PhoneStorage(dir, relay).readCache().transcripts.keys)

        // deleteHostCache removes only the targeted host via lightweight HostHeader decode.
        storage.saveConversation(
            keyA,
            TranscriptState(loaded = true)
                .withItems(listOf(item("m3", text = "back again", seq = 3, thread = "t1"))),
        )
        storage.deleteHostCache("host-a")
        assertFalse(canonicalA.exists())
        assertEquals(setOf(keyB), storage.readCache().transcripts.keys)
    }

    @Test
    fun idleMetadataUpdateRetains500MsDelayWhileCacheWriterIsBusy() = runTest {
        val dir = temporary.newFolder()
        val baseDispatcher = StandardTestDispatcher(testScheduler)
        var holdNextSave = false
        val heldSaveRunnables = ArrayList<Runnable>()
        val gatedIo =
            object : CoroutineDispatcher() {
                override fun dispatch(
                    context: kotlin.coroutines.CoroutineContext,
                    block: Runnable,
                ) {
                    if (holdNextSave) {
                        heldSaveRunnables.add(block)
                    } else {
                        baseDispatcher.dispatch(context, block)
                    }
                }
            }
        val relay = ScriptedRelay()
        val snapshot = Fixtures.legacySnapshot()
        relay.responder = { _, call, _ ->
            when (call) {
                "snapshot" -> snapshot.toJson()
                else -> JsonObject(emptyMap())
            }
        }
        val store =
            ThreadStore(
                relay,
                backgroundScope,
                baseDispatcher,
                storageDirectory = dir,
                io = gatedIo,
            )
        store.start()
        relay.incoming.trySend(relay.openUpdate)
        relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()

        // Gate the active initial disk write so cacheWriter is genuinely busy mid-I/O.
        holdNextSave = true
        advanceTimeBy(ThreadStore.IDLE_CACHE_DEBOUNCE_MS + 1)
        runCurrent()
        assertTrue(
            heldSaveRunnables.isNotEmpty(),
            "initial cache write must be suspended inside io",
        )

        // While that disk write is still outstanding, queue a streaming update AND an idle rename.
        store.apply(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "tools",
                            threadId = Fixtures.SHIP,
                            running = listOf("t9"),
                        )
                    )
            }
        )
        val renamed =
            snapshot.threads.first { it.id == Fixtures.SHIP }.copy(title = "Renamed while busy")
        store.apply(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(kind = "thread", threadId = Fixtures.SHIP, thread = renamed)
                    )
            }
        )

        // Release the active disk write and verify the follow-up idle write lands at 500ms (not
        // 2,500ms).
        holdNextSave = false
        val toRun = heldSaveRunnables.toList()
        heldSaveRunnables.clear()
        toRun.forEach(Runnable::run)
        runCurrent()
        advanceTimeBy(ThreadStore.IDLE_CACHE_DEBOUNCE_MS + 1)
        runCurrent()
        val restored =
            PhoneStorage(dir, relay.url).readCache().hosts.first { it.id == Fixtures.MAC }
        assertEquals(
            "Renamed while busy",
            restored.snapshot?.threadById(Fixtures.SHIP)?.title,
            "idle metadata update queued during active disk I/O must persist within 500ms",
        )
    }

    @Test
    fun terminalStatusDuringSnapshotSyncFlushesActiveTranscriptCacheImmediately() = runTest {
        val dir = temporary.newFolder()
        val dispatcher = StandardTestDispatcher(testScheduler)
        val snapshotGate = CompletableDeferred<JsonElement>()
        val snapshotCalls = AtomicInteger(0)
        val relay =
            object : RelayTransport {
                override val url: String = "wss://sync-flush.invalid/client"
                val incoming = Channel<RelayUpdate>(Channel.UNLIMITED)
                override val updates = incoming
                override val hostConnections: StateFlow<Map<String, ConnectionState>> =
                    MutableStateFlow(emptyMap())
                override val openUpdate = RelayUpdate.State(ConnectionState.Open)

                override suspend fun start() = Unit

                override suspend fun close() {
                    incoming.close()
                }

                override suspend fun networkSwitched(): Boolean = false

                override suspend fun reconnectNow(fresh: Boolean): Boolean = false

                override suspend fun call(
                    host: String,
                    name: String,
                    args: JsonElement,
                ): JsonElement =
                    when (name) {
                        "snapshot" ->
                            if (snapshotCalls.incrementAndGet() == 1) {
                                Fixtures.legacySnapshot().toJson()
                            } else {
                                snapshotGate.await()
                            }
                        "transcript_page" -> Fixtures.transcriptPage().toJson()
                        else -> JsonObject(emptyMap())
                    }
            }
        val store =
            ThreadStore(relay, backgroundScope, dispatcher, storageDirectory = dir, io = dispatcher)
        val key = ThreadKey(Fixtures.MAC, Fixtures.SHIP)
        store.start()
        relay.incoming.trySend(relay.openUpdate)
        relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()
        store.ensureTranscript(key)
        runCurrent()
        advanceTimeBy(ThreadStore.IDLE_CACHE_DEBOUNCE_MS + 1)
        runCurrent()

        // Start a snapshot refresh so sync.ready == false while the active transcript is loaded.
        store.resync(Fixtures.MAC)
        runCurrent()
        assertEquals(2, snapshotCalls.get())

        // Deliver a final item + terminal status while sync.ready == false: must flush immediately!
        store.apply(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "item",
                            threadId = Fixtures.SHIP,
                            item =
                                item(
                                    "during-sync",
                                    ItemKind.Assistant,
                                    ItemState.Running,
                                    text = "Finished during resync",
                                    thread = Fixtures.SHIP,
                                ),
                        )
                    )
            }
        )
        store.apply(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "status",
                            threadId = Fixtures.SHIP,
                            status = ThreadStatus.Idle,
                        )
                    )
            }
        )
        runCurrent()
        val cached = PhoneStorage(dir, relay.url).readCache().transcripts[key]
        assertTrue(
            cached?.items?.any { it.id == "during-sync" && it.state == ItemState.Complete } == true,
            "terminal status received while sync.ready == false must still flush conversation cache immediately",
        )
        snapshotGate.complete(Fixtures.legacySnapshot().toJson())
        runCurrent()
    }

    @Test
    fun multiRelayCoalescingPreservesDisconnectReconnectBoundaryAndStaysBoundedUnderChurn() =
        runBlocking {
            val epA =
                RiverPilotAddress.Iroh(
                    "a".repeat(64),
                    listOf("https://relay.example/"),
                    Lookup.Public,
                    listOf("192.0.2.1:7842"),
                )
            val epB =
                RiverPilotAddress.Iroh(
                    "b".repeat(64),
                    listOf("https://relay.example/"),
                    Lookup.Public,
                    listOf("192.0.2.2:7842"),
                )
            val pairingA = DirectPairing(null, epA, "host-a", "Host A", "dev-a")
            val pairingB = DirectPairing(null, epB, "host-b", "Host B", "dev-b")

            val snapshotCallsA = AtomicInteger(0)
            val snapshotCallsB = AtomicInteger(0)
            val snapshotResult = """{"threads":[],"items":[],"queued":[],"alerts":{}}"""

            class SessionConn(private val hostId: String, private val counter: AtomicInteger) :
                WebSocketConnection {
                val incoming = Channel<String>(Channel.UNLIMITED)
                override val keepsItselfAlive: Boolean = true

                override suspend fun send(text: String) {
                    val obj = RiverPilotJson.parseToJsonElement(text).jsonObject
                    val host = obj["host"]?.jsonPrimitive?.content ?: return
                    val id = obj["id"]?.jsonPrimitive?.long ?: return
                    if (obj["call"]?.jsonPrimitive?.content == "snapshot") {
                        counter.incrementAndGet()
                        incoming.trySend(
                            """{"type":"result","host":"$host","id":$id,"result":$snapshotResult}"""
                        )
                    }
                }

                override suspend fun receive(): String =
                    incoming.receiveCatching().getOrNull() ?: throw java.io.IOException("closed")

                override suspend fun ping() = Unit

                override fun close() {
                    incoming.close()
                }
            }

            val connA1 = SessionConn("host-a", snapshotCallsA)
            val connA2 = SessionConn("host-a", snapshotCallsA)
            val connB = SessionConn("host-b", snapshotCallsB)
            val aIndex = AtomicInteger(0)

            val relay =
                MultiRelay(
                    url = "wss://river-pilot.invalid/client",
                    initialPairings = listOf(pairingA, pairingB),
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epA ->
                                        Admission(
                                            if (aIndex.getAndIncrement() == 0) connA1 else connA2,
                                            pairingA,
                                        )
                                    epB -> Admission(connB, pairingB)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    dispatcher = Dispatchers.Default.limitedParallelism(1),
                    timing =
                        RelayTiming(
                            connectTimeout = 2_000,
                            firstBackoff = 20,
                            maxBackoff = 50,
                            pingEvery = 60_000,
                            pongTimeout = 10_000,
                        ),
                    slotDispatcherFactory = { Dispatchers.Default.limitedParallelism(1) },
                )
            try {
                relay.start()
                connA1.incoming.trySend(
                    """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
                )
                connB.incoming.trySend(
                    """{"type":"hosts","hosts":[{"id":"host-b","name":"Host B","protocol":1,"version":"1.0"}]}"""
                )
                withTimeout(5_000) {
                    while (true) {
                        val u = relay.updates.receive()
                        if (
                            u is RelayUpdate.Hosts &&
                                u.hosts.map { it.id }.toSet() == setOf("host-a", "host-b")
                        ) {
                            break
                        }
                    }
                }

                // Saturate the outbound channel so subsequent host transitions coalesce in
                // pendingUpdates.
                repeat(45) { i ->
                    connB.incoming.trySend(
                        """{"type":"event","host":"host-b","event":"custom","payload":{"seq":$i}}"""
                    )
                }
                withTimeout(5_000) {
                    var stable = 0
                    while (stable < 3) {
                        kotlinx.coroutines.delay(15)
                        if (!connB.incoming.isEmpty) stable++ else stable = 0
                    }
                }

                // Disconnect A and reconnect A on connA2 (no proxy!), plus drive 12 repeated
                // transient-host churn updates while the consumer is stalled.
                connA2.incoming.trySend(
                    """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
                )
                connA1.close()
                withTimeout(5_000) { while (!connA2.incoming.isEmpty) kotlinx.coroutines.delay(10) }
                repeat(12) { n ->
                    connA2.incoming.trySend(
                        """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"},{"id":"transient-$n","name":"T$n","protocol":1,"version":"1.0"}]}"""
                    )
                    connA2.incoming.trySend(
                        """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
                    )
                }
                withTimeout(5_000) { while (!connA2.incoming.isEmpty) kotlinx.coroutines.delay(10) }
                kotlinx.coroutines.delay(30)
                assertTrue(
                    relay.pendingControlSegmentCount() <= 1,
                    "repeated control churn must stay collapsed into at most 1 pending ControlSegment",
                )

                // Now drain all updates and verify the removal boundary for A was NOT erased and
                // transient hosts never leaked into the settled host list.
                val hostUpdates = ArrayList<Set<String>>()
                withTimeout(5_000) {
                    while (true) {
                        val u = relay.updates.receive()
                        if (u is RelayUpdate.Hosts) {
                            val ids = u.hosts.map { it.id }.toSet()
                            hostUpdates.add(ids)
                            if (hostUpdates.size >= 2 && ids == setOf("host-a", "host-b")) break
                        }
                    }
                }
                assertTrue(
                    hostUpdates.any { "host-a" !in it && "host-b" in it },
                    "coalescing must preserve A's disconnect boundary while keeping B online: $hostUpdates",
                )
                assertEquals(setOf("host-a", "host-b"), hostUpdates.last())
                assertTrue(
                    hostUpdates.size <= 3,
                    "repeated transient churn must stay bounded instead of queuing dozens of Hosts frames: $hostUpdates",
                )
            } finally {
                relay.close()
            }
        }

    @Test
    fun multiRelayPartialControlSegmentDequeuePreservesReplacementOpenIdentity() = runBlocking {
        val epA =
            RiverPilotAddress.Iroh(
                "a".repeat(64),
                listOf("https://relay.example/"),
                Lookup.Public,
                listOf("192.0.2.1:7842"),
            )
        val pairingA = DirectPairing(null, epA, "host-a", "Host A", "dev-a")
        val snapshotCalls = AtomicInteger(0)

        class SnapConn : WebSocketConnection {
            val incoming = Channel<String>(Channel.UNLIMITED)
            override val keepsItselfAlive: Boolean = true

            override suspend fun send(text: String) {
                val obj = RiverPilotJson.parseToJsonElement(text).jsonObject
                val host = obj["host"]?.jsonPrimitive?.content ?: return
                val id = obj["id"]?.jsonPrimitive?.long ?: return
                if (obj["call"]?.jsonPrimitive?.content == "snapshot") {
                    snapshotCalls.incrementAndGet()
                    incoming.trySend(
                        """{"type":"result","host":"$host","id":$id,"result":{"threads":[],"items":[],"queued":[],"alerts":{}}}"""
                    )
                }
            }

            override suspend fun receive(): String =
                incoming.receiveCatching().getOrNull() ?: throw java.io.IOException("closed")

            override suspend fun ping() = Unit

            override fun close() {
                incoming.close()
            }
        }

        val conn1 = SnapConn()
        val conn2 = SnapConn()
        val admits = AtomicInteger(0)
        val relay =
            MultiRelay(
                url = "wss://river-pilot.invalid/client",
                initialPairings = listOf(pairingA),
                routes = {
                    object : DirectRoute {
                        override val hasConnectDeadline = false

                        override suspend fun admit(
                            request: RelayRequest,
                            claim: PairingClaim?,
                            confirm: (digits: String) -> Unit,
                        ): Admission =
                            Admission(if (admits.getAndIncrement() == 0) conn1 else conn2, pairingA)
                    }
                },
                dispatcher = Dispatchers.Default.limitedParallelism(1),
                timing =
                    RelayTiming(
                        connectTimeout = 2_000,
                        firstBackoff = 20,
                        maxBackoff = 50,
                        pingEvery = 60_000,
                        pongTimeout = 10_000,
                    ),
                slotDispatcherFactory = { Dispatchers.Default.limitedParallelism(1) },
            )
        val storeScope =
            kotlinx.coroutines.CoroutineScope(
                kotlinx.coroutines.SupervisorJob() + Dispatchers.Default.limitedParallelism(1)
            )
        val store = ThreadStore(relay, storeScope, Dispatchers.Default, prefetchLimit = 0)
        try {
            relay.start()
            conn1.incoming.trySend(
                """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
            )
            withTimeout(5_000) {
                while (true) {
                    val u = relay.updates.receive()
                    if (u is RelayUpdate.Hosts && u.hosts.map { it.id } == listOf("host-a")) break
                }
            }
            // Fill MultiRelay's 24-slot outbound channel plus 4 events in pendingUpdates (< 8 slot
            // credit so RelayClient's own channel stays unblocked and conn1.close() reconnects
            // conn2 immediately while MultiRelay.channel is full).
            repeat(28) { i ->
                conn1.incoming.trySend(
                    """{"type":"event","host":"host-a","event":"custom","payload":{"seq":$i}}"""
                )
            }
            withTimeout(5_000) { while (!conn1.incoming.isEmpty) kotlinx.coroutines.delay(10) }
            kotlinx.coroutines.delay(30)
            // Reconnect on conn2 while channel is full so [Connecting/Offline, Open, Hosts] sits in
            // a
            // single ControlSegment behind the blocked forwarder.
            conn2.incoming.trySend(
                """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
            )
            conn1.close()
            withTimeout(5_000) { while (!conn2.incoming.isEmpty) kotlinx.coroutines.delay(10) }

            // Consume 5 events so the forwarder drains the 4 queued events, pops the
            // ControlSegment, sends its first frame (Offline/Connecting) into the freed slot, and
            // suspends mid-segment on the replacement Open frame; then inject a host-list rename.
            withTimeout(5_000) { repeat(5) { relay.updates.receive() } }
            withTimeout(5_000) {
                while (relay.pendingControlSegmentCount() > 0) kotlinx.coroutines.delay(5)
            }
            conn2.incoming.trySend(
                """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A Renamed","protocol":1,"version":"1.0"}]}"""
            )
            withTimeout(5_000) { while (!conn2.incoming.isEmpty) kotlinx.coroutines.delay(10) }

            // Attach ThreadStore to consume remaining frames and confirm snapshot succeeds on the
            // replacement Open identity (callOn would reject if Open had been dropped!).
            store.start()
            withTimeout(5_000) {
                while (
                    store.host("host-a")?.syncGeneration != 1 ||
                        store.host("host-a")?.name != "Host A Renamed"
                ) {
                    kotlinx.coroutines.delay(10)
                }
            }
            assertEquals(1, snapshotCalls.get())
            assertEquals("Host A Renamed", store.host("host-a")?.name)
        } finally {
            relay.close()
            storeScope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
        }
    }

    @Test
    fun multiRelayCancelPairingAbortsInFlightReplacementAfterOldClientCloseSuspends() =
        runBlocking {
            val epA =
                RiverPilotAddress.Iroh(
                    "a".repeat(64),
                    listOf("https://relay.example/"),
                    Lookup.Public,
                    listOf("192.0.2.1:7842"),
                )
            val epB =
                RiverPilotAddress.Iroh(
                    "b".repeat(64),
                    listOf("https://relay.example/"),
                    Lookup.Public,
                    listOf("192.0.2.2:7842"),
                )
            val link1 = PairingLink(epA, ByteArray(32) { 1 }.base64Url(), "host-a", "Host A")
            val link2 = PairingLink(epB, ByteArray(32) { 2 }.base64Url(), "host-b", "Host B")

            val firstAdmitStarted = CompletableDeferred<Unit>()
            val secondAdmitCount = AtomicInteger(0)
            val releaseFirstSlot = CompletableDeferred<Unit>()
            val firstSlotBlocked = CompletableDeferred<Unit>()
            val slotCount = AtomicInteger(0)

            val relay =
                MultiRelay(
                    url = "wss://river-pilot.invalid/client",
                    initialPairings = emptyList(),
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission {
                                if (addr == epA) {
                                    firstAdmitStarted.complete(Unit)
                                    return CompletableDeferred<Admission>().await()
                                } else {
                                    secondAdmitCount.incrementAndGet()
                                    return CompletableDeferred<Admission>().await()
                                }
                            }
                        }
                    },
                    dispatcher = Dispatchers.Default.limitedParallelism(1),
                    timing =
                        RelayTiming(
                            connectTimeout = 2_000,
                            firstBackoff = 50,
                            maxBackoff = 100,
                            pingEvery = 60_000,
                            pongTimeout = 10_000,
                        ),
                    slotDispatcherFactory = {
                        val idx = slotCount.incrementAndGet()
                        val backing = Dispatchers.Default.limitedParallelism(1)
                        if (idx == 1) {
                            object : CoroutineDispatcher() {
                                private val dispatches = AtomicInteger(0)

                                override fun dispatch(
                                    context: kotlin.coroutines.CoroutineContext,
                                    block: Runnable,
                                ) {
                                    backing.dispatch(context) {
                                        // Delay close() dispatch for pairing #1 so cancelPairing()
                                        // can race in.
                                        if (
                                            dispatches.incrementAndGet() >= 3 &&
                                                !releaseFirstSlot.isCompleted
                                        ) {
                                            firstSlotBlocked.complete(Unit)
                                            runBlocking { releaseFirstSlot.await() }
                                        }
                                        block.run()
                                    }
                                }
                            }
                        } else {
                            backing
                        }
                    },
                )
            try {
                relay.start()
                relay.startPairing(1L, link1, "Pixel")
                withTimeout(5_000) { firstAdmitStarted.await() }

                // Start replacement pairing #2; it suspends closing pairing #1's client.
                val start2 = launch { relay.startPairing(2L, link2, "Pixel") }
                withTimeout(5_000) { firstSlotBlocked.await() }

                // Cancel while pairing #2 is suspended in cancelPairingLocked().
                relay.cancelPairing()
                releaseFirstSlot.complete(Unit)
                withTimeout(5_000) { start2.join() }

                assertNull(
                    relay.pairingConnection.value,
                    "cancelled replacement pairing must not install itself",
                )
                assertEquals(
                    0,
                    secondAdmitCount.get(),
                    "cancelled replacement pairing must never start dialing",
                )
            } finally {
                releaseFirstSlot.complete(Unit)
                relay.close()
            }
        }

    @Test
    fun multiRelayPauseDrainsPendingUpdatesBeforeCloseAndRetiringRepairIsNotRestartedByResume() =
        runBlocking {
            val epA =
                RiverPilotAddress.Iroh(
                    "a".repeat(64),
                    listOf("https://relay.example/"),
                    Lookup.Public,
                    listOf("192.0.2.1:7842"),
                )
            val epB =
                RiverPilotAddress.Iroh(
                    "b".repeat(64),
                    listOf("https://relay.example/"),
                    Lookup.Public,
                    listOf("192.0.2.2:7842"),
                )
            val pairingA = DirectPairing(null, epA, "host-a", "Host A", "dev-a")
            val pairingB = DirectPairing(null, epB, "host-b", "Host B", "dev-b")
            val linkA = PairingLink(epA, ByteArray(32) { 7 }.base64Url(), "host-a", "Host A")

            val releaseOldDrain = CompletableDeferred<Unit>()
            val oldDrainSealed = CompletableDeferred<Unit>()
            val oldAdmits = AtomicInteger(0)

            class GatedSealConn(
                private val holdDrain: Boolean = false,
                private val hostId: String = "host-a",
            ) : WebSocketConnection {
                val incoming = Channel<String>(Channel.UNLIMITED)
                @Volatile var sealed = false
                override val keepsItselfAlive: Boolean = true

                override suspend fun send(text: String) {
                    val obj = RiverPilotJson.parseToJsonElement(text).jsonObject
                    val id = obj["id"]?.jsonPrimitive?.long ?: return
                    incoming.trySend("""{"type":"result","host":"$hostId","id":$id,"result":{}}""")
                }

                override suspend fun receive(): String {
                    if (holdDrain && sealed) {
                        oldDrainSealed.complete(Unit)
                        releaseOldDrain.await()
                    }
                    return incoming.receiveCatching().getOrNull()
                        ?: throw java.io.IOException("closed")
                }

                override suspend fun ping() = Unit

                override fun seal() {
                    sealed = true
                    if (holdDrain) {
                        incoming.trySend(
                            """{"type":"event","host":"$hostId","event":"custom","payload":{"seq":1}}"""
                        )
                    }
                    incoming.close()
                }

                override fun close() {
                    incoming.close()
                }
            }

            val oldConn = GatedSealConn(holdDrain = true, hostId = "host-a")
            val newConn = GatedSealConn(holdDrain = false, hostId = "host-a")
            val connB = GatedSealConn(holdDrain = false, hostId = "host-b")

            val relay =
                MultiRelay(
                    url = "wss://river-pilot.invalid/client",
                    initialPairings = listOf(pairingA, pairingB),
                    routes = { addr ->
                        object : DirectRoute {
                            override val hasConnectDeadline = false

                            override suspend fun admit(
                                request: RelayRequest,
                                claim: PairingClaim?,
                                confirm: (digits: String) -> Unit,
                            ): Admission =
                                when (addr) {
                                    epA ->
                                        if (claim != null) Admission(newConn, pairingA)
                                        else {
                                            oldAdmits.incrementAndGet()
                                            Admission(oldConn, pairingA)
                                        }
                                    epB -> Admission(connB, pairingB)
                                    else -> error("unexpected $addr")
                                }
                        }
                    },
                    dispatcher = Dispatchers.Default.limitedParallelism(1),
                    timing =
                        RelayTiming(
                            connectTimeout = 2_000,
                            firstBackoff = 50,
                            maxBackoff = 100,
                            pingEvery = 60_000,
                            pongTimeout = 10_000,
                        ),
                    slotDispatcherFactory = { Dispatchers.Default.limitedParallelism(1) },
                )
            try {
                relay.start()
                oldConn.incoming.trySend(
                    """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A","protocol":1,"version":"1.0"}]}"""
                )
                connB.incoming.trySend(
                    """{"type":"hosts","hosts":[{"id":"host-b","name":"Host B","protocol":1,"version":"1.0"}]}"""
                )
                withTimeout(5_000) {
                    while (true) {
                        val u = relay.updates.receive()
                        if (
                            u is RelayUpdate.Hosts &&
                                u.hosts.map { it.id }.toSet() == setOf("host-a", "host-b")
                        )
                            break
                    }
                }

                // Start re-pair for host-a: promotion seals oldConn and awaits its drain.
                relay.startPairing(1L, linkA, "Pixel")
                withTimeout(5_000) { oldDrainSealed.await() }

                // Concurrent resume() & removePairing(host-b) while oldConn is retiring must NOT
                // restart oldConn or throw ConcurrentModificationException.
                relay.resume(fresh = false)
                relay.removePairing("host-b")
                assertEquals(
                    1,
                    oldAdmits.get(),
                    "retiring slot must never be restarted by concurrent resume()",
                )

                newConn.incoming.trySend(
                    """{"type":"hosts","hosts":[{"id":"host-a","name":"Host A New","protocol":1,"version":"1.0"}]}"""
                )
                releaseOldDrain.complete(Unit)

                withTimeout(5_000) {
                    while (true) {
                        val u = relay.updates.receive()
                        if (
                            u is RelayUpdate.Hosts &&
                                u.hosts.singleOrNull()?.let {
                                    it.id == "host-a" && it.name == "Host A New"
                                } == true
                        ) {
                            break
                        }
                    }
                }

                // Enqueue a deletion right before pause(), then immediately close() after pause()
                // returns: forwarder drain barrier guarantees the deletion is already in channel.
                newConn.incoming.trySend(
                    """{"type":"event","host":"host-a","event":"river-pilot-event","payload":{"kind":"threadDeleted","threadId":"t-paused","deleted":true}}"""
                )
                assertTrue(relay.pause())
                relay.close()

                var sawDeletion = false
                while (true) {
                    val u = relay.updates.tryReceive().getOrNull() ?: break
                    val ev = (u as? RelayUpdate.Event)?.decoded as? DecodedPayload.Event
                    if (ev?.event?.kind == "threadDeleted" && ev.event.threadId == "t-paused")
                        sawDeletion = true
                }
                assertTrue(
                    sawDeletion,
                    "pause() must drain queued deletion frames into channel before returning",
                )
            } finally {
                releaseOldDrain.complete(Unit)
                relay.close()
            }
        }

    // -------------------------------------------------------------------------
    // S4: Burst coalescing & causal ordering preservation
    // -------------------------------------------------------------------------

    @Test
    fun burstStreamingDeltasCoalesceToSingleEmissionWhilePreservingCausalOrder() = runTest {
        val relay = ScriptedRelay()
        val dispatcher = StandardTestDispatcher(testScheduler)
        val store = ThreadStore(relay, backgroundScope, dispatcher, prefetchLimit = 0)
        val key = ThreadKey(Fixtures.MAC, "t-burst")
        val snapshot =
            Fixtures.legacySnapshot()
                .copy(
                    threads = listOf(thread("t-burst", status = ThreadStatus.Running)),
                    items = emptyList(),
                    queued = emptyList(),
                )
        val initialPage =
            TranscriptPage(
                "t-burst",
                listOf(item("u1", ItemKind.User, seq = 1, text = "Hi", thread = "t-burst")),
            )
        relay.responder = { _, call, _ ->
            when (call) {
                "snapshot" -> snapshot.toJson()
                "transcript_page" -> initialPage.toJson()
                else -> JsonObject(emptyMap())
            }
        }
        store.start()
        relay.incoming.trySend(relay.openUpdate)
        relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()
        store.ensureTranscript(key)
        runCurrent()

        val observed = mutableListOf<TranscriptState>()
        val collector =
            backgroundScope.launch { store.observeTranscript(key).collect { observed.add(it) } }
        runCurrent()
        observed.clear()

        // Single isolated event arrives with zero extra latency.
        fun delta(
            id: String,
            text: String,
            at: String? = null,
            state: ItemState = ItemState.Running,
        ): RelayUpdate.Event {
            val item =
                Item(
                    id = id,
                    threadId = "t-burst",
                    kind = ItemKind.Assistant,
                    text = text,
                    state = state,
                    at = at,
                )
            return RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap()))
                .also {
                    it.decoded =
                        DecodedPayload.Event(
                            RuntimeEvent(kind = "item", threadId = "t-burst", item = item)
                        )
                }
        }

        relay.incoming.trySend(delta("a1", "One", at = "2026-10-19T17:00:00.000Z"))
        runCurrent()
        assertEquals(1, observed.size, "isolated event must emit immediately")
        assertEquals("One", observed.last().items.last().text)
        observed.clear()

        // Burst of 20 consecutive deltas for the same item coalesces into 1 emission while keeping
        // earliest `at`.
        for (i in 2..21) {
            relay.incoming.trySend(
                delta("a1", "Chunk $i", at = if (i == 2) "2026-10-19T17:00:01.000Z" else null)
            )
        }
        runCurrent()
        assertEquals(
            1,
            observed.size,
            "20 queued streaming deltas for one item must coalesce into 1 emission",
        )
        assertEquals("Chunk 21", observed.last().items.last().text)
        assertEquals("2026-10-19T17:00:00.000Z", observed.last().items.last().at)
        observed.clear()

        // Mixed burst with turn-end and new item preserves exact causal order.
        relay.incoming.trySend(delta("a1", "Done", state = ItemState.Complete))
        relay.incoming.trySend(
            RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                it.decoded =
                    DecodedPayload.Event(
                        RuntimeEvent(
                            kind = "reply",
                            threadId = "t-burst",
                            human = true,
                            itemId = "a1",
                        )
                    )
            }
        )
        relay.incoming.trySend(delta("a2", "Next turn", state = ItemState.Running))
        runCurrent()
        val finalItems = store.transcript(key).items
        assertEquals(listOf("u1", "a1", "a2"), finalItems.map { it.id })
        assertEquals("Done", finalItems[1].text)
        assertEquals(true, finalItems[1].reply)
        assertEquals("Next turn", finalItems[2].text)
        collector.cancel()
    }

    // -------------------------------------------------------------------------
    // Warmed-up JVM throughput benchmarks (S1, S2, S3, S4)
    // -------------------------------------------------------------------------

    @Test
    fun benchmarkThroughputS1ToS4() = runTest {
        // S1: 500 background deltas across 4 prefetched closed 100-item threads
        val s1Relay = ScriptedRelay()
        val s1Dispatcher = StandardTestDispatcher(testScheduler)
        val s1Store = ThreadStore(s1Relay, backgroundScope, s1Dispatcher, prefetchLimit = 4)
        val bgThreads =
            (1..4).map { thread("bg-$it", status = ThreadStatus.Running, position = it) }
        val bgSnapshot =
            Fixtures.legacySnapshot()
                .copy(threads = bgThreads, items = emptyList(), queued = emptyList())
        val bgPages =
            bgThreads.associate { t -> t.id to TranscriptPage(t.id, makeHeavyItems(t.id, 100)) }
        s1Relay.responder = { _, call, args ->
            when (call) {
                "snapshot" -> bgSnapshot.toJson()
                "transcript_page" ->
                    bgPages
                        .getValue((args as JsonObject).getValue("threadId").jsonPrimitive.content)
                        .toJson()
                else -> JsonObject(emptyMap())
            }
        }
        s1Store.start()
        s1Relay.incoming.trySend(s1Relay.openUpdate)
        s1Relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()
        val bgFrames =
            (0 until 500).map { step ->
                val tid = "bg-${(step % 4) + 1}"
                val item =
                    Item(
                        id = "stream-$tid",
                        threadId = tid,
                        kind = ItemKind.Assistant,
                        text = "Token chunk ".repeat((step / 4) + 1),
                        state = ItemState.Running,
                    )
                RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                    it.decoded =
                        DecodedPayload.Event(
                            RuntimeEvent(kind = "item", threadId = tid, item = item)
                        )
                }
            }
        repeat(2) { for (frame in bgFrames) s1Store.apply(frame) }
        val s1Ns = measureNanoTime { for (frame in bgFrames) s1Store.apply(frame) }

        // S2: 10,000 RelayToClient.parse frames (single-pass vs legacy JsonElement double-parse)
        val rawFrames = Fixtures.eventFrames().map { it.toString() }
        repeat(5_000) { i ->
            val raw = rawFrames[i % rawFrames.size]
            val f = RelayToClient.parse(raw)
            if (f is RelayToClient.Event && f.decoded == null && f.event == "river-pilot-event")
                f.payload.decode<RuntimeEvent>()
            val legacy = RelayToClient.from(RiverPilotJson.parseToJsonElement(raw))
            if (legacy is RelayToClient.Event && legacy.event == "river-pilot-event")
                legacy.payload.decode<RuntimeEvent>()
        }
        var s2LegacyDecoded = 0
        val s2LegacyNs = measureNanoTime {
            repeat(10_000) { i ->
                val legacy =
                    RelayToClient.from(
                        RiverPilotJson.parseToJsonElement(rawFrames[i % rawFrames.size])
                    )
                if (legacy is RelayToClient.Event) {
                    when (legacy.event) {
                        "river-pilot-event" -> {
                            legacy.payload.decode<RuntimeEvent>()
                            s2LegacyDecoded++
                        }
                        "river-pilot-warps" -> {
                            legacy.payload.decode<List<Warp>>()
                            s2LegacyDecoded++
                        }
                    }
                }
            }
        }
        var s2NewDecoded = 0
        val s2NewNs = measureNanoTime {
            repeat(10_000) { i ->
                val f = RelayToClient.parse(rawFrames[i % rawFrames.size])
                if (f is RelayToClient.Event) {
                    when (f.event) {
                        "river-pilot-event" -> {
                            (f.decoded as? DecodedPayload.Event)?.event
                                ?: f.payload.decode<RuntimeEvent>()
                            s2NewDecoded++
                        }
                        "river-pilot-warps" -> {
                            (f.decoded as? DecodedPayload.Warps)?.warps
                                ?: f.payload.decode<List<Warp>>()
                            s2NewDecoded++
                        }
                    }
                }
            }
        }
        assertEquals(s2LegacyDecoded, s2NewDecoded)

        // S3: 40 sidebar + 160-item conversation PhoneStorage writes
        val s3Dir = temporary.newFolder()
        val storage = PhoneStorage(s3Dir, "wss://bench-s3.invalid/client")
        val bigSnapshot =
            Fixtures.snapshot()
                .copy(
                    threads =
                        (1..120).map {
                            thread("t-$it", title = "Thread title number $it", position = it)
                        }
                )
        val host =
            HostState(Fixtures.MAC, "Mac", online = true, lastSeen = 1000L, snapshot = bigSnapshot)
        val s3Key = ThreadKey(Fixtures.MAC, "t-1")
        val s3State =
            TranscriptState(loaded = true)
                .withItems(
                    (1..160).map { i ->
                        item(
                            "m-$i",
                            text = "Long assistant reply ".repeat(300),
                            seq = i.toLong(),
                            thread = "t-1",
                        )
                    }
                )
        repeat(10) {
            storage.saveSidebar(host)
            storage.saveConversation(s3Key, s3State)
        }
        val s3Ns = measureNanoTime {
            repeat(40) {
                storage.saveSidebar(host)
                storage.saveConversation(s3Key, s3State)
            }
        }

        // S4: 500 burst streaming deltas on an open 120-item thread (bursts of 20)
        val s4Relay = ScriptedRelay()
        val s4Dispatcher = StandardTestDispatcher(testScheduler)
        val s4Store = ThreadStore(s4Relay, backgroundScope, s4Dispatcher, prefetchLimit = 0)
        val openKey = ThreadKey(Fixtures.MAC, "open-1")
        val openSnapshot =
            Fixtures.legacySnapshot()
                .copy(
                    threads = listOf(thread("open-1", status = ThreadStatus.Running)),
                    items = emptyList(),
                    queued = emptyList(),
                )
        val openPage = TranscriptPage("open-1", makeHeavyItems("open-1", 120))
        s4Relay.responder = { _, call, _ ->
            when (call) {
                "snapshot" -> openSnapshot.toJson()
                "transcript_page" -> openPage.toJson()
                else -> JsonObject(emptyMap())
            }
        }
        s4Store.start()
        s4Relay.incoming.trySend(s4Relay.openUpdate)
        s4Relay.incoming.trySend(RelayUpdate.Hosts(listOf(HostInfo(Fixtures.MAC, "Mac", 1, "1.0"))))
        runCurrent()
        s4Store.ensureTranscript(openKey)
        runCurrent()
        assertTrue(s4Store.transcript(openKey).entries.isNotEmpty())

        val openDeltas =
            (1..500).map { step ->
                val item =
                    Item(
                        id = "live-reply",
                        threadId = "open-1",
                        kind = ItemKind.Assistant,
                        text = "Streaming word $step ".repeat(step.coerceAtMost(100)),
                        state = ItemState.Running,
                    )
                RelayUpdate.Event(Fixtures.MAC, "river-pilot-event", JsonObject(emptyMap())).also {
                    it.decoded =
                        DecodedPayload.Event(
                            RuntimeEvent(kind = "item", threadId = "open-1", item = item)
                        )
                }
            }
        // Warmup
        repeat(2) {
            var idx = 0
            while (idx < openDeltas.size) {
                val end = (idx + 20).coerceAtMost(openDeltas.size)
                for (j in idx until end) s4Relay.incoming.trySend(openDeltas[j])
                runCurrent()
                s4Store.transcript(openKey).entries
                idx = end
            }
        }
        var s4Emissions = 0
        val emitJob =
            backgroundScope.launch { s4Store.observeTranscript(openKey).collect { s4Emissions++ } }
        runCurrent()
        s4Emissions = 0
        val s4Ns = measureNanoTime {
            var idx = 0
            while (idx < openDeltas.size) {
                val end = (idx + 20).coerceAtMost(openDeltas.size)
                for (j in idx until end) s4Relay.incoming.trySend(openDeltas[j])
                runCurrent()
                s4Store.transcript(openKey).entries
                idx = end
            }
        }
        emitJob.cancel()

        println("BENCH_FINAL_S1_500_BG_DELTAS_MS=${"%.2f".format(s1Ns / 1_000_000.0)}")
        println(
            "BENCH_FINAL_S2_10000_FRAMES_LEGACY_MS=${"%.2f".format(s2LegacyNs / 1_000_000.0)} " +
                "SINGLE_PASS_MS=${"%.2f".format(s2NewNs / 1_000_000.0)} " +
                "SPEEDUP=${"%.2f".format(s2LegacyNs.toDouble() / s2NewNs.toDouble())}x"
        )
        println("BENCH_FINAL_S3_40_CACHE_SAVES_MS=${"%.2f".format(s3Ns / 1_000_000.0)}")
        println(
            "BENCH_FINAL_S4_500_BURST_DELTAS_MS=${"%.2f".format(s4Ns / 1_000_000.0)} " +
                "EMISSIONS=$s4Emissions"
        )
        assertTrue(
            s4Emissions in 1..40,
            "500 deltas in bursts of 20 should coalesce far below 500 emissions (actual=$s4Emissions)",
        )
    }
}
