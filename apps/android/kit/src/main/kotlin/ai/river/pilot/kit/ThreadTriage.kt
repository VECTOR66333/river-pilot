package ai.river.pilot.kit

import java.time.Instant

/** A thread's state in the sidebar. The labels and marks remain distinct without colour. */
enum class ThreadMark(val label: String) {
    Waiting("Needs you"),
    Failed("Failed"),
    Disconnected("Disconnected"),
    Stopped("Stopped"),
    Delegating("Delegating"),
    Running("Working"),
    Unread("Unread"),
    Quiet("Idle"),
}

val ThreadRow.mark: ThreadMark get() = thread.mark(attention == Attention.Waiting)

fun RiverPilotThread.mark(needsYou: Boolean): ThreadMark =
    when {
        needsYou -> ThreadMark.Waiting
        status == ThreadStatus.Failed -> ThreadMark.Failed
        status == ThreadStatus.Disconnected -> ThreadMark.Disconnected
        status == ThreadStatus.Killed -> ThreadMark.Stopped
        status == ThreadStatus.Delegating -> ThreadMark.Delegating
        status == ThreadStatus.Running || compacting == true -> ThreadMark.Running
        unread -> ThreadMark.Unread
        else -> ThreadMark.Quiet
    }

val ThreadMark.needsAttention: Boolean
    get() = this == ThreadMark.Waiting || this == ThreadMark.Failed || this == ThreadMark.Disconnected

/** Owner-scoped rows for cross-computer triage, search and addressing a message. */
object ThreadTriage {
    fun fleet(hosts: List<HostState>, includeBacklog: Boolean = false, orderingHost: String? = null, preferredOrderingHost: String? = null): List<ThreadRow> {
        val owned = hosts.sortedBy { it.id }.flatMap { host ->
            val snapshot = host.snapshot ?: return@flatMap emptyList()
            val own = snapshot.threads.ifEmpty { snapshot.sidebarThreads.orEmpty().filter { it.host == host.id }.map { it.thread } }
            val activity = ActivityIndex(snapshot)
            // The host's warps: a live `river-pilot-warps` event renames them there, not in the snapshot.
            val warps = host.warps.associateBy { it.id }
            own.mapNotNull { thread ->
                if (thread.placement == Placement.Retired) return@mapNotNull null
                val attention = ThreadGrouping.attention(thread, activity.needsAttention(thread.id))
                val row = ThreadRow(host.id, host.name, host.online, thread, attention, warps[thread.warp]?.name, activity.label(thread))
                row.takeIf { includeBacklog || thread.placement == Placement.Active || row.mark.needsAttention }
            }
        }
        // Unlinked computers still appear in search. Append them in unified sidebar order.
        val order = mutableMapOf<ThreadKey, Int>()
        fun append(display: String?) {
            for (section in ThreadGrouping.byWarp(hosts, display, preferredOrderingHost = preferredOrderingHost)) {
                for (row in section.rows) order.putIfAbsent(row.key, order.size)
            }
        }
        append(orderingHost)
        if (!ThreadGrouping.isAllHosts(orderingHost) && owned.any { it.key !in order }) append(null)
        return owned.sortedBy { order[it.key] ?: Int.MAX_VALUE }
    }

    fun needsYou(fleet: List<ThreadRow>): List<ThreadRow> =
        fleet.filter { it.mark.needsAttention }.sortedBy { if (it.mark == ThreadMark.Waiting) 0 else 1 }

    fun chief(rows: List<ThreadRow>, host: String?): ThreadRow? =
        rows.firstOrNull { it.hostId == host && it.thread.delegate == true } ?: rows.firstOrNull { it.thread.delegate == true }

    /** Add activity labels without changing the display computer's family order. */
    fun sections(
        hosts: List<HostState>,
        hostId: String?,
        placement: Placement,
        preferredOrderingHost: String? = null,
        pairedHostNames: Map<String, String> = emptyMap(),
    ): List<WarpSection> {
        val activity = hosts.associate { it.id to ActivityIndex(it.snapshot) }
        return ThreadGrouping.byWarp(hosts, hostId, placement, preferredOrderingHost, pairedHostNames).map { section ->
            section.copy(rows = section.rows.map { row -> row.copy(activity = (activity[row.hostId] ?: emptyActivity).label(row.thread)) })
        }
    }

    private val emptyActivity = ActivityIndex(null)

    private class ActivityIndex(private val snapshot: Snapshot?) {
        private val requests = snapshot?.items.orEmpty().filter { it.isPendingRequest }.associateByFirst { it.threadId }
        private val tools = snapshot?.items.orEmpty().mapNotNull { item -> item.tool?.let { item.id to it.name } }.toMap()
        private val children = snapshot?.threads.orEmpty().filter { it.isRunning }.mapNotNull { it.parent }.groupingBy { it }.eachCount()

        private fun hasAlert(threadId: String) = (snapshot?.alerts?.get(threadId) ?: 0) > 0

        fun needsAttention(threadId: String) = threadId in requests || hasAlert(threadId)

        fun label(thread: RiverPilotThread): String? {
            val tool = thread.runningTools?.lastOrNull()?.let { tools[it] ?: it }
            return activity(thread, requests[thread.id]?.kind, hasAlert(thread.id), tool, children[thread.id] ?: 0)
        }
    }

    private fun activity(thread: RiverPilotThread, request: ItemKind?, alert: Boolean, tool: String?, runningChildren: Int): String? =
        when {
            request == ItemKind.Approval -> "Needs your approval"
            request == ItemKind.Question || thread.status == ThreadStatus.Waiting -> "Asked you a question"
            alert -> "Has an alert for you"
            thread.status == ThreadStatus.Failed -> "Stopped before it finished"
            thread.status == ThreadStatus.Disconnected -> "Lost its connection"
            thread.status == ThreadStatus.Killed -> "Stopped"
            thread.status == ThreadStatus.Delegating -> when (runningChildren) {
                0 -> "Waiting on its subthreads"
                1 -> "Waiting on 1 subthread"
                else -> "Waiting on $runningChildren subthreads"
            }
            thread.compacting == true -> "Compacting its context"
            thread.status == ThreadStatus.Running && thread.retry != null -> "Retrying the model"
            thread.status == ThreadStatus.Running -> tool?.let { ToolKind.from(it).activity } ?: "Thinking"
            thread.unread -> "Finished"
            else -> null
        }

    data class Member(val row: ThreadRow, val depth: Int)
    data class Fold(val members: List<Member>, val quiet: Int)

    /** Rows already follow family order. Keep the whole family of a request, including its quiet parents. */
    fun fold(
        rows: List<ThreadRow>,
        expanded: Boolean,
        now: Instant,
        needsOnly: Boolean = false,
        foldIdle: Boolean = true,
    ): Fold {
        val parents = if (rows.all { it.parentResolved }) null else ParentLookup(rows.map { it.key })
        val depthByKey = mutableMapOf<ThreadKey, Int>()
        val families = mutableListOf<MutableList<Member>>()
        for (row in rows) {
            val parentKey =
                if (row.parentResolved) row.resolvedParentKey
                else row.thread.parent?.let { parents?.resolveParentKey(row.hostId, it) }
            val depth = parentKey?.let { depthByKey[it] }?.plus(1) ?: 0
            if (depth == 0 || families.isEmpty()) families.add(mutableListOf())
            depthByKey[row.key] = depth
            families.last().add(Member(row, depth))
        }
        if (needsOnly) {
            val urgent = families.filter { family -> family.any { it.row.mark.needsAttention } }
                .sortedBy { family -> if (family.any { it.row.mark == ThreadMark.Waiting }) 0 else 1 }
            return Fold(urgent.flatten(), 0)
        }
        if (!foldIdle) return Fold(families.flatten(), 0)
        val cutoff = now.minusSeconds(3_600)
        val quiet = families.filter { family ->
            family.all { member ->
                val row = member.row
                val last = row.thread.lastUsedAt?.let { runCatching { Instant.parse(it) }.getOrNull() }
                row.mark == ThreadMark.Quiet && row.thread.sidebarPending != true && row.thread.delegation != "result_ready" && (last == null || last < cutoff)
            }
        }
        if (quiet.size <= 4 || quiet.size == families.size) return Fold(families.flatten(), 0)
        val hidden = quiet.mapTo(hashSetOf()) { it.first().row.id }
        return Fold(if (expanded) families.flatten() else families.filterNot { it.first().row.id in hidden }.flatten(), quiet.size)
    }

    /** Backlog shows families separately, but the arrange sheet moves whole warps. */
    fun arrangeSections(sections: List<WarpSection>): List<WarpSection> {
        val seen = mutableSetOf<String>()
        return sections.filter { it.warpId == null || seen.add(it.warpId) }
    }

    /** move_warp takes the first thread of the block the moved warp must precede. */
    fun moveBefore(sections: List<WarpSection>, warp: String, target: Int): String? {
        val others = sections.filterNot { it.warpId == warp }
        val warps = others.filter { it.warpId != null }
        val next = warps.getOrNull(target) ?: warps.lastOrNull()?.let { others.getOrNull(others.indexOf(it) + 1) }
        return next?.rows?.firstOrNull()?.thread?.id
    }

    /** A transcript page can trail the live snapshot in either direction. */
    fun docked(thread: String, snapshot: List<Item>, entries: List<TranscriptEntry>): Item? {
        fun Item.requestInThread(): Boolean = threadId == thread && (kind == ItemKind.Question || kind == ItemKind.Approval)
        val known = snapshot.asSequence().filter { it.requestInThread() }.associateBy { it.id }
        val shown = entries.asSequence().filterIsInstance<TranscriptEntry.Message>().map { it.item }.filter { it.requestInThread() }.associateBy { it.id }
        // A resolved version from either source takes precedence over the older pending copy.
        return (known.keys + shown.keys).mapNotNull { id ->
            val fresh = known[id]
            val loaded = shown[id]
            if (fresh?.isPendingRequest == false || loaded?.isPendingRequest == false) null else fresh ?: loaded
        }.minWithOrNull(compareBy({ it.at.orEmpty() }, { it.id }))
    }
}
