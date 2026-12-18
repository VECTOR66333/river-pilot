package ai.river.pilot.kit

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

enum class DocSegment {
    Plans,
    Briefs,
}

/** A plan's steps done, of those not dropped. */
@Serializable data class DocProgress(val done: Int, val total: Int)

@Serializable
data class PlanSummary(
    val id: String,
    val title: String,
    val state: String? = null,
    val threadId: String? = null,
    val threadTitle: String? = null,
    val summary: String? = null,
    val kind: String? = null,
    val tasks: DocProgress? = null,
    val at: String? = null,
    val revision: Double? = null,
)

@Serializable
data class BriefSummary(
    val id: String,
    val title: String,
    val summary: String? = null,
    val threadId: String? = null,
    val threadTitle: String? = null,
    val at: String? = null,
    val revision: Double? = null,
)

@Serializable data class PlanTask(val id: String, val content: String, val status: String? = null)

@Serializable
data class PlanDetail(
    val id: String,
    val title: String? = null,
    val summary: String? = null,
    val text: String? = null,
    val state: String? = null,
    val threadId: String? = null,
    val threadTitle: String? = null,
    val todos: List<PlanTask>? = null,
    val kind: String? = null,
    val revision: Long? = null,
    val builtRevision: Long? = null,
    val host: String? = null,
) {
    fun isBuilding(owner: HostState?): Boolean =
        state == "building" ||
            (state == "active" &&
                builtRevision != null &&
                builtRevision == revision &&
                threadId?.let { owner?.thread(it)?.status } == ThreadStatus.Running)
}

data class PlanBuild(val owner: ThreadKey, val id: String, val revision: Long, val generation: Int)

/** Separate attempts (even for the same revision) each require a fresh read after the reply. */
class BuildAttempt(val target: PlanBuild, val status: Status) {
    enum class Status {
        Starting,
        Accepted,
        Unconfirmed,
    }
}

@Serializable
data class BriefDetail(
    val id: String,
    val title: String? = null,
    val summary: String? = null,
    val text: String? = null,
    val threadId: String? = null,
    val threadTitle: String? = null,
)

data class HostDocuments(val plans: List<PlanSummary>, val briefs: List<BriefSummary>)

/** What a document's card shows besides its page: all of it from the list, needing no read. */
data class DocCard(
    val id: String,
    val title: String,
    val thread: String? = null,
    val summary: String? = null,
    val progress: DocProgress? = null,
    val completed: Boolean = false,
    val at: String? = null,
    val revision: Double? = null,
) {
    /** The version a preview was read for: a changed document is read again. */
    val version: String
        get() = "$id|${revision ?: 0.0}|${at ?: ""}"

    companion object {
        fun fromPlan(plan: PlanSummary): DocCard =
            DocCard(
                id = plan.id,
                title = plan.title,
                thread = plan.threadTitle,
                summary = plan.summary,
                progress = plan.tasks,
                completed = plan.state == "completed",
                at = plan.at,
                revision = plan.revision,
            )

        fun fromBrief(brief: BriefSummary): DocCard =
            DocCard(
                id = brief.id,
                title = brief.title,
                thread = brief.threadTitle,
                summary = brief.summary,
                at = brief.at,
                revision = brief.revision,
            )
    }
}

/** The start of a document, as much as its card has room for. */
data class DocPreview(
    val steps: List<PlanTask> = emptyList(),
    val lines: List<Line> = emptyList(),
) {
    data class Line(val text: String, val heading: Boolean = false)

    companion object {
        private const val LIMIT = 8
        private const val CHARACTERS = 1200

        fun build(title: String, steps: List<PlanTask>? = null, text: String? = null): DocPreview {
            val activeSteps = steps.orEmpty().filter { it.status != "cancelled" }.take(LIMIT)
            if (activeSteps.isNotEmpty() || text == null) {
                return DocPreview(steps = activeSteps)
            }
            val collected = mutableListOf<Line>()
            for (block in MarkdownParser.blocks(text.take(CHARACTERS))) {
                collected += linesOf(block)
                if (collected.size > LIMIT) break
            }
            // The card shows the title already.
            val first = collected.firstOrNull()
            if (first != null && first.heading && first.text == title) {
                collected.removeAt(0)
            }
            return DocPreview(lines = collected.take(LIMIT))
        }

        private fun linesOf(block: MarkdownBlock): List<Line> =
            when (block) {
                is MarkdownBlock.Paragraph -> listOf(Line(text = plain(block.inline)))
                is MarkdownBlock.Heading -> listOf(Line(text = plain(block.inline), heading = true))
                is MarkdownBlock.Code -> listOf(Line(text = block.text))
                is MarkdownBlock.Quote -> block.blocks.flatMap(::linesOf)
                is MarkdownBlock.Listing ->
                    block.items.take(LIMIT).flatMapIndexed { index, item ->
                        item.flatMap(::linesOf).mapIndexed { at, line ->
                            if (at == 0) {
                                val marker = if (block.ordered) "${index + 1}." else "•"
                                Line(text = "$marker ${line.text}")
                            } else {
                                line
                            }
                        }
                    }
                is MarkdownBlock.Table ->
                    (listOf(block.header) + block.rows.take(LIMIT)).map { row ->
                        Line(text = row.joinToString("  ") { cell -> plain(cell) })
                    }
                MarkdownBlock.Rule -> emptyList()
            }

        private fun plain(inline: List<Inline>): String = MarkdownParser.plain(inline).trim()
    }
}

data class DecodedPlans(val plans: List<PlanSummary>, val threadIndex: Map<String, String>)

/** Thrown when a `plans` or `read_brief` reply does not match any supported wire envelope. */
class MalformedDocumentsException(message: String) : IllegalStateException(message)

/** Wire decoders for `plans`, `plan`, and `read_brief` replies. */
object DocumentsDecoder {
    fun decodePlans(value: JsonElement): DecodedPlans {
        val threadIndex = buildThreadIndex(value)
        val rawItems =
            when (value) {
                is JsonArray -> value
                is JsonObject -> {
                    val field = value["plans"] ?: value["items"]
                    field as? JsonArray
                        ?: throw MalformedDocumentsException("Unexpected plans response.")
                }
                else -> throw MalformedDocumentsException("Unexpected plans response.")
            }
        val plans =
            rawItems
                .mapNotNull { decodePlanSummary(it, threadIndex) }
                .filter { it.kind == "plan" || it.kind == null }
        return DecodedPlans(plans = plans, threadIndex = threadIndex)
    }

    fun decodeBriefs(
        value: JsonElement,
        threadIndex: Map<String, String> = emptyMap(),
    ): List<BriefSummary> {
        val rawItems =
            when (value) {
                is JsonArray -> value
                is JsonObject ->
                    value["briefs"] as? JsonArray
                        ?: throw MalformedDocumentsException("Unexpected briefs response.")
                else -> throw MalformedDocumentsException("Unexpected briefs response.")
            }
        return rawItems.mapNotNull { decodeBriefSummary(it, threadIndex) }
    }

    fun decodePlanDetail(value: JsonElement): PlanDetail? {
        if (value is JsonNull) return null
        val obj = value as? JsonObject ?: return null
        val id = obj.stringOrNull("id") ?: return null
        if (obj.boolOrNull("trashed") == true) return null
        val todos =
            (obj["todos"] as? JsonArray)?.mapNotNull { item ->
                val taskObj = item as? JsonObject ?: return@mapNotNull null
                val taskId = taskObj.stringOrNull("id") ?: return@mapNotNull null
                val content = taskObj.stringOrNull("content") ?: return@mapNotNull null
                PlanTask(id = taskId, content = content, status = taskObj.stringOrNull("status"))
            }
        return PlanDetail(
            id = id,
            title = obj.stringOrNull("title") ?: obj.stringOrNull("name"),
            summary = obj.stringOrNull("summary") ?: obj.stringOrNull("overview"),
            text = obj.stringOrNull("text"),
            state = obj.stringOrNull("state"),
            threadId = obj.stringOrNull("threadId"),
            threadTitle = obj.stringOrNull("threadTitle"),
            todos = todos,
            kind = obj.stringOrNull("kind"),
            revision = (obj["revision"] as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull,
            builtRevision = (obj["builtRevision"] as? JsonPrimitive)?.longOrNull,
            host = obj.stringOrNull("host"),
        )
    }

    fun decodeBriefDetail(value: JsonElement): BriefDetail? {
        if (value is JsonNull) return null
        val obj = value as? JsonObject ?: return null
        val id = obj.stringOrNull("id") ?: return null
        if (obj.boolOrNull("trashed") == true) return null
        return BriefDetail(
            id = id,
            title = obj.stringOrNull("title"),
            summary = obj.stringOrNull("summary"),
            text = obj.stringOrNull("text"),
            threadId = obj.stringOrNull("threadId"),
            threadTitle = obj.stringOrNull("threadTitle"),
        )
    }

    private fun buildThreadIndex(value: JsonElement): Map<String, String> {
        val obj = value as? JsonObject ?: return emptyMap()
        val threads = obj["threads"] ?: return emptyMap()
        val index = LinkedHashMap<String, String>()
        when (threads) {
            is JsonArray -> {
                for (entry in threads) {
                    val item = entry as? JsonObject ?: continue
                    val id = item.stringOrNull("id") ?: continue
                    val title = item.stringOrNull("title") ?: continue
                    index[id] = title
                }
            }
            is JsonObject -> {
                for ((id, entry) in threads) {
                    val title =
                        (entry as? JsonPrimitive)?.takeIf { it.isString }?.content
                            ?: (entry as? JsonObject)?.stringOrNull("title")
                            ?: ""
                    index[id] = title
                }
            }
            else -> Unit
        }
        return index
    }

    private fun decodePlanSummary(
        value: JsonElement,
        threadIndex: Map<String, String>,
    ): PlanSummary? {
        val obj = value as? JsonObject ?: return null
        val id = obj.stringOrNull("id") ?: return null
        if (obj.boolOrNull("trashed") == true) return null
        val tasksObj = obj["tasks"] as? JsonObject
        val progress =
            tasksObj?.intOrNull("total")?.let { total ->
                DocProgress(done = tasksObj.intOrNull("done") ?: 0, total = total)
            }
        val threadId = obj.stringOrNull("threadId")
        val threadTitle = obj.stringOrNull("threadTitle") ?: threadId?.let { threadIndex[it] }
        return PlanSummary(
            id = id,
            title = obj.stringOrNull("title") ?: obj.stringOrNull("name") ?: "Untitled",
            state = obj.stringOrNull("state"),
            threadId = threadId,
            threadTitle = threadTitle,
            summary = obj.stringOrNull("summary") ?: obj.stringOrNull("overview"),
            kind = obj.stringOrNull("kind"),
            tasks = progress,
            at = obj.stringOrNull("at"),
            revision = obj.doubleOrNull("revision"),
        )
    }

    private fun decodeBriefSummary(
        value: JsonElement,
        threadIndex: Map<String, String>,
    ): BriefSummary? {
        val obj = value as? JsonObject ?: return null
        val id = obj.stringOrNull("id") ?: return null
        if (obj.boolOrNull("trashed") == true) return null
        val threadId = obj.stringOrNull("threadId")
        val threadTitle = obj.stringOrNull("threadTitle") ?: threadId?.let { threadIndex[it] }
        return BriefSummary(
            id = id,
            title = obj.stringOrNull("title") ?: "Untitled",
            summary = obj.stringOrNull("summary"),
            threadId = threadId,
            threadTitle = threadTitle,
            at = obj.stringOrNull("at"),
            revision = obj.doubleOrNull("revision"),
        )
    }

    private fun JsonObject.stringOrNull(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun JsonObject.boolOrNull(key: String): Boolean? =
        (this[key] as? JsonPrimitive)?.booleanOrNull

    private fun JsonObject.intOrNull(key: String): Int? =
        (this[key] as? JsonPrimitive)?.let { it.intOrNull ?: it.doubleOrNull?.toInt() }

    private fun JsonObject.doubleOrNull(key: String): Double? =
        (this[key] as? JsonPrimitive)?.doubleOrNull
}

/** Cached documents and lazily loaded previews for one host. */
data class HostDocsState(
    val plans: List<PlanSummary> = emptyList(),
    val briefs: List<BriefSummary> = emptyList(),
    /** True only once the host has answered a list call, so an empty list is known to be empty. */
    val loaded: Boolean = false,
    val error: String? = null,
    val previews: Map<String, DocPreview> = emptyMap(),
    val builds: Map<String, BuildAttempt> = emptyMap(),
) {
    fun preview(segment: DocSegment, version: String): DocPreview? =
        previews[previewKey(segment, version)]

    companion object {
        fun previewKey(segment: DocSegment, version: String): String = "${segment.name}|$version"
    }
}

/**
 * Holds each host's Plans & Briefs lists and lazily fetched card previews across tab switches and
 * reader pushes, evicting a preview only when its document's version changes or the host is
 * forgotten.
 */
class DocsStore {
    private val _hosts = MutableStateFlow<Map<String, HostDocsState>>(emptyMap())
    val hosts: StateFlow<Map<String, HostDocsState>> = _hosts
    private val epochs = HashMap<String, Long>()
    private val refreshGenerations = HashMap<String, Long>()

    fun state(hostId: String): HostDocsState = _hosts.value[hostId] ?: HostDocsState()

    /** Never infer a revision from a card or route a build through a different host. */
    fun buildTarget(
        store: ThreadStore,
        hostId: String,
        generation: Int,
        plan: PlanDetail,
    ): PlanBuild? {
        val owner = ThreadKey(hostId, plan.threadId ?: return null)
        val host = store.currentOwner(owner, generation) ?: return null
        val snapshot = host.snapshot ?: return null
        val caps = snapshot.capabilities ?: return null
        if (
            caps.documents != true ||
                caps.buildPlan != true ||
                plan.host?.let { it != hostId } == true ||
                plan.id.isBlank() ||
                plan.id.trim() != plan.id ||
                (plan.kind != null && plan.kind != "plan") ||
                plan.state != "active" ||
                plan.isBuilding(host)
        )
            return null
        val thread = host.thread(owner.thread) ?: return null
        if (
            thread.status.turnUnfinished ||
                thread.placement == Placement.Retired ||
                thread.setup != null ||
                snapshot.queued.any { it.threadId == owner.thread }
        )
            return null
        val revision = plan.revision?.takeIf { it > 0 } ?: return null
        val state = state(hostId)
        val listed = state.plans.firstOrNull { it.id == plan.id }
        if (listed?.revision != null && listed.revision > revision) return null
        val attempt = state.builds[plan.id]
        if (
            attempt?.status == BuildAttempt.Status.Starting ||
                (attempt?.status == BuildAttempt.Status.Accepted &&
                    attempt.target.revision == revision &&
                    attempt.target.owner == owner &&
                    plan.builtRevision != revision)
        )
            return null
        return PlanBuild(owner, plan.id, revision, generation)
    }

    suspend fun build(store: ThreadStore, plan: PlanDetail, confirmed: PlanBuild) {
        val hostId = confirmed.owner.host
        if (buildTarget(store, hostId, confirmed.generation, plan) != confirmed) return
        val pending = BuildAttempt(confirmed, BuildAttempt.Status.Starting)
        fun publish(attempt: BuildAttempt) {
            _hosts.update { current ->
                val state = current[hostId] ?: HostDocsState()
                if (attempt !== pending && state.builds[confirmed.id] !== pending) current
                else
                    current +
                        (hostId to state.copy(builds = state.builds + (confirmed.id to attempt)))
            }
        }
        publish(pending)
        var status = BuildAttempt.Status.Unconfirmed
        try {
            val args = buildJsonObject {
                put("threadId", confirmed.owner.thread)
                put("id", confirmed.id)
                put("revision", confirmed.revision)
            }
            val reply =
                store.callOwner(confirmed.owner, confirmed.generation, "build_plan", args)
                    as? JsonObject
            if (
                reply?.get("id") == args["id"] &&
                    reply?.get("threadId") == args["threadId"] &&
                    reply?.get("builtRevision") == args["revision"]
            )
                status = BuildAttempt.Status.Accepted
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A stale revision and a lost reply both require a new read, never an automatic retry.
        } finally {
            publish(BuildAttempt(confirmed, status))
        }
    }

    suspend fun refresh(store: ThreadStore, hostId: String) {
        val (epoch, generation) =
            synchronized(epochs) {
                val nextGeneration = (refreshGenerations[hostId] ?: 0L) + 1L
                refreshGenerations[hostId] = nextGeneration
                (epochs[hostId] ?: 0L) to nextGeneration
            }
        _hosts.update { current ->
            val existing = current[hostId] ?: HostDocsState()
            current + (hostId to existing.copy(error = null))
        }
        try {
            val docs = store.listDocuments(hostId)
            val isLatest =
                synchronized(epochs) {
                    (epochs[hostId] ?: 0L) == epoch && refreshGenerations[hostId] == generation
                }
            if (!isLatest) return
            val validKeys = buildSet {
                for (plan in docs.plans) {
                    add(HostDocsState.previewKey(DocSegment.Plans, DocCard.fromPlan(plan).version))
                }
                for (brief in docs.briefs) {
                    add(
                        HostDocsState.previewKey(
                            DocSegment.Briefs,
                            DocCard.fromBrief(brief).version,
                        )
                    )
                }
            }
            _hosts.update { current ->
                val existing = current[hostId] ?: HostDocsState()
                current +
                    (hostId to
                        existing.copy(
                            plans = docs.plans,
                            briefs = docs.briefs,
                            loaded = true,
                            error = null,
                            previews = existing.previews.filterKeys { it in validKeys },
                        ))
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            val isLatest =
                synchronized(epochs) {
                    (epochs[hostId] ?: 0L) == epoch && refreshGenerations[hostId] == generation
                }
            if (!isLatest) return
            _hosts.update { current ->
                val existing = current[hostId] ?: HostDocsState()
                // What showed before stays, rather than an error in its place.
                if (existing.loaded) current
                else
                    current +
                        (hostId to
                            existing.copy(
                                error =
                                    "Could not load: ${failure.message ?: failure.javaClass.simpleName}"
                            ))
            }
        }
    }

    /**
     * Reads the start of `card`'s document once per version. A card that cannot be read shows its
     * summary; opening it reports the failure.
     */
    suspend fun loadPreview(
        store: ThreadStore,
        hostId: String,
        segment: DocSegment,
        card: DocCard,
    ) {
        val key = HostDocsState.previewKey(segment, card.version)
        if (_hosts.value[hostId]?.previews?.containsKey(key) == true) return
        val epoch = synchronized(epochs) { epochs[hostId] ?: 0L }
        val preview =
            try {
                when (segment) {
                    DocSegment.Plans -> {
                        val detail = store.plan(hostId, card.id)
                        DocPreview.build(
                            title = card.title,
                            steps = detail.todos,
                            text = detail.text ?: detail.summary,
                        )
                    }
                    DocSegment.Briefs -> {
                        val detail = store.brief(hostId, card.id)
                        DocPreview.build(title = card.title, text = detail.text ?: detail.summary)
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                DocPreview.build(title = card.title, text = card.summary)
            }
        if (synchronized(epochs) { (epochs[hostId] ?: 0L) != epoch }) return
        _hosts.update { current ->
            val existing = current[hostId] ?: HostDocsState()
            current + (hostId to existing.copy(previews = existing.previews + (key to preview)))
        }
    }

    fun forget(hostId: String) {
        synchronized(epochs) {
            epochs[hostId] = (epochs[hostId] ?: 0L) + 1L
            refreshGenerations[hostId] = (refreshGenerations[hostId] ?: 0L) + 1L
        }
        _hosts.update { it - hostId }
    }
}
