package ai.river.pilot.kit

/**
 * Exact UTF-8 encoded byte length of this string, matching `toByteArray(Charsets.UTF_8).size`
 * (including 1-byte replacement for unpaired UTF-16 surrogates) without allocating a `ByteArray`.
 */
internal fun String.utf8ByteLength(): Int {
    var bytes = 0
    var i = 0
    val len = length
    while (i < len) {
        val c = this[i].code
        when {
            c < 0x80 -> bytes += 1
            c < 0x800 -> bytes += 2
            c in 0xD800..0xDBFF -> {
                if (i + 1 < len && this[i + 1].code in 0xDC00..0xDFFF) {
                    bytes += 4
                    i++
                } else {
                    // Java UTF-8 encoder replaces an unpaired surrogate with '?' (1 byte).
                    bytes += 1
                }
            }
            c in 0xDC00..0xDFFF -> bytes += 1
            else -> bytes += 3
        }
        i++
    }
    return bytes
}

/**
 * Applies `river-pilot-event` payloads to a `Snapshot`, as `src/state.ts` does on
 * the desktop and `SnapshotReducer` does on iOS. The snapshot keeps only
 * control items and in-flight tools; transcript items live in
 * `TranscriptReducer`.
 */
object SnapshotReducer {
    fun applyMetadata(
        state: Snapshot,
        event: RuntimeEvent,
    ): Snapshot {
        val item = event.item
        if ((event.kind == "item" || event.kind == "notification") && item != null && !item.isMetadata) {
            if (item.kind != ItemKind.Tool) return state
            val index = state.items.indexOfFirst { it.threadId == event.threadId && it.id == item.id }
            if (index < 0) return state
            val items = state.items.filterNot { it.threadId == event.threadId && it.id == item.id }
            return state.copy(items = items)
        }
        return apply(state, event.copy(items = event.items?.filter { it.isMetadata }))
    }

    fun apply(
        initial: Snapshot,
        event: RuntimeEvent,
    ): Snapshot {
        if (event.kind == "sidebar") return SidebarReducer.apply(initial, event)
        var state = initial
        event.outstandingRequests?.let { state = state.copy(outstandingRequests = it) }
        if (event.kind == "call") return state
        if (event.kind == "retry") {
            val discarded = event.discarded.orEmpty().toSet()
            state = state.copy(threads = state.threads.map { if (it.id == event.threadId) it.copy(retry = event.retry) else it })
            if (discarded.isNotEmpty()) {
                state = state.copy(items = state.items.filterNot { it.threadId == event.threadId && it.id in discarded })
            }
            return state
        }
        if (event.kind == "threadDeleted") {
            return state.copy(
                alerts = state.alerts - event.threadId,
                outstandingRequests =
                    state.outstandingRequests?.filter { it.callerId != event.threadId && it.threadId != event.threadId },
                threads = state.threads.filterNot { it.id == event.threadId },
                retiredTitles = state.retiredTitles?.minus(event.threadId),
                sidebarThreads =
                    if (event.deleted == true) state.sidebarThreads?.filterNot { it.id == event.threadId } else state.sidebarThreads,
                items = state.items.filterNot { it.threadId == event.threadId },
                queued = state.queued.filterNot { it.threadId == event.threadId },
            )
        }
        event.queued?.let { queued ->
            return state.copy(queued = state.queued.filterNot { it.threadId == event.threadId } + queued)
        }
        event.thread?.let { thread ->
            event.items?.let { items ->
                state = state.copy(items = state.items.filterNot { it.threadId == event.threadId } + items)
            }
            return state.copy(
                threads =
                    (state.threads.filterNot { it.id == event.threadId } + thread)
                        .sortedWith(compareBy({ it.position ?: Int.MAX_VALUE }, { it.id })),
            )
        }
        if (event.kind == "compacting" || event.kind == "tools" || event.status != null) {
            val threadIndex = state.threads.indexOfFirst { it.id == event.threadId }
            if (threadIndex >= 0) {
                val thread = state.threads[threadIndex]
                var updated = thread
                if (event.kind == "compacting") updated = updated.copy(compacting = event.compacting)
                if (event.kind == "tools") {
                    updated = updated.copy(runningTools = event.running, waitingOnTools = event.waiting)
                }
                val status = event.status
                if (status != null) {
                    updated = updated.copy(status = status)
                    if (!(status == ThreadStatus.Running || status == ThreadStatus.Waiting || status == ThreadStatus.Delegating)) {
                        updated = updated.copy(compacting = false, runningTools = emptyList(), waitingOnTools = false)
                    }
                }
                if (updated != thread) {
                    state = state.copy(threads = state.threads.toMutableList().also { it[threadIndex] = updated })
                }
            }
        }
        event.item?.let { item ->
            val index = state.items.indexOfFirst { it.id == item.id && it.threadId == event.threadId }
            val previous = state.items.getOrNull(index)
            if (previous != null && previous.isControl && previous.state == ItemState.Resolved) return initial
            if (item.kind == ItemKind.System) {
                val was = if (previous?.kind == ItemKind.System && previous.state != ItemState.Resolved) 1 else 0
                val delta = (if (item.state != ItemState.Resolved) 1 else 0) - was
                if (delta != 0) {
                    val count = (state.alerts[event.threadId] ?: 0) + delta
                    state =
                        state.copy(alerts = if (count == 0) state.alerts - event.threadId else state.alerts + (event.threadId to count))
                }
            }
            state =
                if (previous != null) {
                    val merged = item.copy(at = previous.at ?: item.at)
                    state.copy(items = state.items.toMutableList().also { it[index] = merged })
                } else {
                    state.copy(items = state.items + item)
                }
        }
        if (event.status?.endsTurn == true) {
            state = state.copy(items = state.items.map { if (it.threadId == event.threadId) endTurn(it) else it })
        }
        return state
    }
}

internal fun endTurn(item: Item): Item =
    when {
        item.kind == ItemKind.Approval && item.state == ItemState.Pending -> item.copy(state = ItemState.Resolved)
        (item.kind == ItemKind.Reasoning || item.kind == ItemKind.Assistant) && item.state == ItemState.Running ->
            item.copy(state = ItemState.Complete)
        else -> item
    }

/**
 * Keeps one thread's transcript in `seq` order and applies live events to
 * it, as `src/transcripts.ts` does on the desktop.
 */
object TranscriptReducer {
    fun merge(
        current: List<Item>,
        incoming: List<Item>,
    ): List<Item> {
        val byId = LinkedHashMap<String, Item>()
        for (item in current) byId[item.id] = item
        for (item in incoming) byId[item.id] = mergeItem(byId[item.id], item)
        return uncovered(byId.values.sortedBy { it.seq ?: Long.MAX_VALUE })
    }

    /**
     * `items`, in seq order, without the tool calls and reasoning a work summary already counts:
     * a summary stands for every item from its `seq` through `work.through`, so one of them held
     * as an item of its own, as the snapshot holds a call in flight, would be counted twice. An
     * item the conversation shows is never inside a summary and is always kept.
     */
    private fun uncovered(items: List<Item>): List<Item> {
        if (items.none { it.work != null }) return items
        var through = Long.MIN_VALUE
        return items.filter { item ->
            val seq = item.seq ?: return@filter true
            val work = item.work
            if (work != null) {
                through = maxOf(through, work.through)
                true
            } else {
                seq > through || item.showsInConversation
            }
        }
    }

    fun mergeItem(
        previous: Item?,
        item: Item,
    ): Item {
        // A run is what the host counted when it was read: the newest read of it wins.
        if (item.work != null) return item
        // A run is named by its first item, so this is a live event for one of the items it counts. The run stays whole.
        if (previous?.work != null) return previous
        if (previous != null &&
            (previous.state == ItemState.Resolved || (previous.state == ItemState.Complete && item.state == ItemState.Running))
        ) {
            // A later page can supply answers that the first resolved record did not carry.
            if (!item.showsRecordedAnswers || (previous.showsRecordedAnswers && (!previous.recordedPreview || item.recordedPreview))) return previous
        }
        return wholeText(previous, item).copy(
            notification = item.notification ?: previous?.notification,
            reply = item.reply ?: previous?.reply,
            answers = item.answers ?: previous?.answers,
            seq = previous?.seq ?: item.seq,
            at = previous?.at ?: item.at,
        )
    }

    /**
     * `item`, with the whole text `previous` holds when `item` is the same write of it cut short:
     * a row read again carries the first 1 KiB of a reply whose rest was already read. The host
     * counts its writes of a reply in `rev`, so the same `rev`, length and beginning are the same
     * text. An item without `rev` or one still being written is read again.
     */
    fun wholeText(
        previous: Item?,
        incoming: Item,
    ): Item {
        // Question replies are immutable. A compact refresh or an old host may omit answers we
        // already hold whole. Keep only the recorded response, so other fields can still update.
        val item = if (previous != null && !previous.recordedPreview &&
            (incoming.recordedPreview || (previous.isQuestionReply && (incoming.message == null || incoming.isQuestionReply) && incoming.recordedQuestions.isEmpty())) &&
            previous.recordedQuestions.any { it.answer != null }
        ) {
            incoming.copy(message = previous.message, request = previous.request, answerTo = previous.answerTo, recordedPreview = false)
        } else if (previous?.isQuestionReply == true && incoming.message == null && incoming.answerTo == null) {
            incoming.copy(answerTo = previous.answerTo, message = previous.message)
        } else incoming
        val bytes = item.textBytes ?: return item
        if (previous == null || previous.textBytes != null || item.rev == null || previous.rev != item.rev) return item
        if (item.state != ItemState.Complete || !previous.text.startsWith(item.text)) return item
        if (previous.text.utf8ByteLength().toLong() != bytes) return item
        return item.copy(text = previous.text, textBytes = null)
    }

    internal sealed interface ApplyResult {
        data object Unchanged : ApplyResult

        data class Replaced(val items: List<Item>, val index: Int, val oldItem: Item, val newItem: Item) : ApplyResult

        data class Appended(val items: List<Item>, val newItem: Item) : ApplyResult

        data class Full(val items: List<Item>) : ApplyResult
    }

    fun apply(
        items: List<Item>,
        event: RuntimeEvent,
    ): List<Item> =
        when (val result = applyDetailed(items, event)) {
            ApplyResult.Unchanged -> items
            is ApplyResult.Replaced -> result.items
            is ApplyResult.Appended -> result.items
            is ApplyResult.Full -> result.items
        }

    internal fun applyDetailed(
        items: List<Item>,
        event: RuntimeEvent,
    ): ApplyResult {
        if (event.kind == "threadDeleted") {
            return if (items.isEmpty()) ApplyResult.Unchanged else ApplyResult.Full(emptyList())
        }
        val discarded = event.discarded
        if (event.kind == "retry" && !discarded.isNullOrEmpty()) {
            val gone = discarded.toSet()
            val kept = items.filterNot { it.id in gone }
            return if (kept.size == items.size) ApplyResult.Unchanged else ApplyResult.Full(kept)
        }
        val incoming = event.item
        if ((event.kind == "item" || event.kind == "notification") && incoming != null) {
            // Live streaming updates almost always target the newest item at the tail.
            val index = items.indexOfLast { it.id == incoming.id }
            if (index >= 0) {
                val previous = items[index]
                val merged = mergeItem(previous, incoming)
                if (merged == previous) return ApplyResult.Unchanged
                if (merged.seq == previous.seq && previous.work == null && merged.work == null) {
                    val next = ArrayList(items).also { it[index] = merged }
                    return ApplyResult.Replaced(next, index, previous, merged)
                }
                val mergedAll = merge(items, listOf(incoming))
                return if (mergedAll == items) ApplyResult.Unchanged else ApplyResult.Full(mergedAll)
            }
            // Fast path for a newly streamed live item (seq == null, not a work summary):
            // merge() places seq == null at the tail with sort key Long.MAX_VALUE and uncovered()
            // always retains items with seq == null.
            if (incoming.seq == null && incoming.work == null) {
                val merged = mergeItem(null, incoming)
                val next = ArrayList<Item>(items.size + 1).apply {
                    addAll(items)
                    add(merged)
                }
                return ApplyResult.Appended(next, merged)
            }
            val mergedAll = merge(items, listOf(incoming))
            return if (mergedAll == items) ApplyResult.Unchanged else ApplyResult.Full(mergedAll)
        }
        if (event.kind == "reply" && event.human == true && event.itemId != null) {
            // The host marks the final answer when the turn ends, as `src/transcripts.ts` applies it.
            val index = items.indexOfLast { it.id == event.itemId }
            if (index < 0 || items[index].reply == true) return ApplyResult.Unchanged
            val previous = items[index]
            val updated = previous.copy(reply = true)
            val next = ArrayList(items).also { it[index] = updated }
            return ApplyResult.Replaced(next, index, previous, updated)
        }
        val fresh = event.items
        // A thread event carries its items again, and a status event the ones the change settled:
        // a reply cut off by Stop arrives there with the text it ended with.
        val settled =
            if (fresh != null && (event.kind == "thread" || event.status != null)) {
                val loaded = items.mapTo(HashSet()) { it.id }
                val matching = fresh.filter { it.id in loaded }
                if (matching.isEmpty()) items else merge(items, matching)
            } else {
                items
            }
        val finalItems =
            if (event.kind != "thread" && event.status?.endsTurn == true) {
                var copy: ArrayList<Item>? = null
                for (i in settled.indices) {
                    val current = settled[i]
                    val ended = endTurn(current)
                    if (ended !== current) {
                        val list = copy ?: ArrayList(settled).also { copy = it }
                        list[i] = ended
                    }
                }
                copy ?: settled
            } else {
                settled
            }
        if (finalItems === items || finalItems == items) return ApplyResult.Unchanged
        return ApplyResult.Full(finalItems)
    }
}

object SidebarReducer {
    fun apply(
        initial: Snapshot,
        event: RuntimeEvent,
    ): Snapshot {
        val updates = event.sidebar ?: return initial
        val current = initial.sidebarThreads ?: return initial
        val threads = HashMap<String, SidebarThread>()
        for (thread in current) threads.putIfAbsent(thread.id, thread)
        for (update in updates) {
            val replacement = update.thread
            val existing = threads[update.id]
            if (update.removed == true || update.deleted == true) {
                threads.remove(update.id)
            } else if (replacement != null && replacement.id == update.id) {
                if (replacement.placement == Placement.Retired) threads.remove(update.id) else threads[update.id] = replacement
            } else if (existing != null) {
                var thread: SidebarThread = existing
                update.status?.let { status ->
                    thread = thread.copy(status = status)
                    if (status.endsTurn) thread = thread.copy(compacting = false)
                }
                update.compacting?.let { thread = thread.copy(compacting = it) }
                threads[update.id] = thread
            }
        }
        return initial.copy(sidebarThreads = threads.values.sortedBy { it.id })
    }
}

object SidebarOrdering {
    fun threads(host: HostState): List<RiverPilotThread> {
        return ThreadGrouping.byWarp(listOf(host), host.id).flatMap { it.rows }.map { it.thread }
    }
}
