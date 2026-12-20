package ai.river.pilot.kit

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.decodeFromStream
import kotlinx.serialization.json.encodeToStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.StandardCopyOption
import java.util.UUID

/** Private to one relay. All reads, encodes and atomic replacements run off the UI thread. */
@OptIn(ExperimentalSerializationApi::class)
internal class PhoneStorage(root: File, relay: String) {
    private val directory = File(root, fileId(relay))
    private val outbox = File(directory, "outbox.json")
    private val starts = File(directory, "thread-starts.json")

    // Separate from both message queues: older clients cannot replay or rewrite these as sends.
    fun readThreadStarts(): List<QueuedThread> = try {
        Files.newInputStream(starts.toPath()).buffered().use { RiverPilotJson.decodeFromStream<List<QueuedThread>>(it) }
    } catch (missing: NoSuchFileException) {
        emptyList()
    }

    fun writeThreadStarts(rows: List<QueuedThread>) = replace(starts, durable = true) {
        RiverPilotJson.encodeToStream(rows, it)
    }

    /**
     * The sends a build from before attachments must not replay: it would send each as a plain
     * message, under a command ID the host may already hold for the real one, and the host
     * refuses an ID with another action. That build reads and
     * rewrites `outbox.json` alone, so after a downgrade these stay here, unsent, for the next
     * upgrade.
     */
    private val newerOutbox = File(directory, "outbox-2.json")

    // Previous builds quarantine a whole outbox on an unknown delivery. Keep explicit queues
    // and their FIFO tails out of both older files until those commands leave the outbox.
    private val afterTurnOutbox = File(directory, "outbox-3.json")
    private var protectedRequests = emptySet<Request>()

    @Serializable
    data class Envelope(val host: String, val send: PendingSend)

    @Serializable
    private data class Request(val host: String, val thread: String, val id: String)

    private fun Envelope.request() = Request(host, send.item.threadId, send.id)

    /** The first entry also remembers request order across a downgrade that rewrites only the plain file. */
    @Serializable
    private data class Placed(val index: Int, val host: String, val send: PendingSend, val order: List<Request>? = null)

    // Older readers require non-null snapshot/items. Keep replica payloads out of both
    // fields so rollback skips them, but still clears and evicts the same cache files.
    @Serializable
    private data class Sidebar(
        val id: String, val name: String, val lastSeen: Long,
        val snapshot: Snapshot? = null, val replica: Snapshot? = null,
        val savedOrder: List<SidebarPosition>? = null,
    ) {
        fun offline(): HostState? {
            val data = replica ?: snapshot ?: return null
            return HostState(
                id, name, online = false, lastSeen = lastSeen, snapshot = data,
                warps = data.warps.orEmpty(), repoUrls = data.repoUrls.orEmpty(), hubCopy = replica != null,
                savedOrder = savedOrder,
            )
        }
    }

    @Serializable
    private data class Conversation(
        val host: String, val thread: String, val before: Long?,
        val items: List<Item>? = null, val replica: List<Item>? = null,
    )

    @Serializable
    private data class HostHeader(val host: String)

    data class Cache(val hosts: List<HostState>, val transcripts: Map<ThreadKey, TranscriptState>)

    /** Last verified command IDs in each file, including the first write of a partially completed save. */
    private var plainCommands = emptySet<String>()
    private var newerCommands = emptySet<String>()
    private var afterTurnCommands = emptySet<String>()
    var savedCommands = emptySet<String>()
        private set

    /** A malformed file is kept intact; the independent, readable files are still restored. */
    fun readOutbox(onQuarantined: (String) -> Unit = {}): List<Envelope> {
        val plain = readQueue<List<Envelope>>(outbox, onQuarantined).orEmpty()
        val newer = readQueue<List<Placed>>(newerOutbox, onQuarantined).orEmpty()
        val afterTurn = readQueue<List<Placed>>(afterTurnOutbox, onQuarantined).orEmpty()
        plainCommands = plain.mapNotNullTo(HashSet()) { it.send.commandId }
        newerCommands = newer.mapNotNullTo(HashSet()) { it.send.commandId }
        rememberProtected(afterTurn)
        savedCommands = plainCommands + newerCommands + afterTurnCommands
        return merge(merge(plain, newer), afterTurn)
    }

    private fun rememberProtected(entries: List<Placed>) {
        protectedRequests = entries.mapTo(HashSet()) { Request(it.host, it.send.item.threadId, it.send.id) }
        afterTurnCommands = entries.mapNotNullTo(HashSet()) { it.send.commandId }
    }

    private fun merge(plain: List<Envelope>, newer: List<Placed>): List<Envelope> {
        if (newer.isEmpty()) return plain
        val order = newer.firstOrNull()?.order
        if (order != null) {
            val remaining = (plain + newer.map { Envelope(it.host, it.send) }).associateByTo(LinkedHashMap()) { it.request() }
            return buildList {
                for (request in order) remaining.remove(request)?.let(::add)
                addAll(remaining.values) // New sends from the older build follow the surviving original requests.
            }
        }
        val entries = ArrayList(plain)
        // The original sidecar format recorded only numeric positions.
        for (placed in newer.sortedBy { it.index }) {
            entries.add(placed.index.coerceIn(0, entries.size), Envelope(placed.host, placed.send))
        }
        return entries
    }

    private inline fun <reified T> readQueue(file: File, onQuarantined: (String) -> Unit): T? = try {
        Files.newInputStream(file.toPath()).buffered().use { RiverPilotJson.decodeFromStream<T>(it) }
    } catch (missing: NoSuchFileException) {
        null
    } catch (malformed: SerializationException) {
        val backup = file.resolveSibling("${file.nameWithoutExtension}.unreadable-${UUID.randomUUID()}.json")
        Files.move(file.toPath(), backup.toPath(), StandardCopyOption.ATOMIC_MOVE)
        onQuarantined(backup.name)
        null
    }

    fun writeOutbox(entries: List<Envelope>) {
        // Never move a protected tail back to an older file after its head is acknowledged:
        // a crash between two replacements would lose it or let a rollback replay it out of order.
        val protectedThreads = HashSet<ThreadKey>()
        // Newer files first: restore coalesces by request ID after a partial write.
        val (afterTurn, older) = writeSidecar(afterTurnOutbox, entries) { entry ->
            val key = ThreadKey(entry.host, entry.send.item.threadId)
            if (entry.send.delivery == Delivery.QueueAfterTurn || entry.request() in protectedRequests) protectedThreads.add(key)
            key in protectedThreads
        }
        rememberProtected(afterTurn)
        try {
            val (newer, plain) = writeSidecar(newerOutbox, older) { !it.send.isLegacyShape }
            newerCommands = newer.mapNotNullTo(HashSet()) { it.send.commandId }
            replace(outbox, durable = true) { RiverPilotJson.encodeToStream(plain, it) }
            plainCommands = plain.mapNotNullTo(HashSet()) { it.send.commandId }
        } finally {
            savedCommands = plainCommands + newerCommands + afterTurnCommands
        }
    }

    /** Partition by format, keeping the original order so a rollback can rewrite the older files. */
    private fun writeSidecar(
        file: File,
        entries: List<Envelope>,
        belongs: (Envelope) -> Boolean,
    ): Pair<List<Placed>, List<Envelope>> {
        val placed = ArrayList<Placed>()
        val older = ArrayList<Envelope>()
        entries.forEachIndexed { index, entry ->
            if (belongs(entry)) {
                val order = if (placed.isEmpty()) entries.map { it.request() } else null
                placed.add(Placed(index, entry.host, entry.send, order))
            } else older.add(entry)
        }
        if (placed.isEmpty()) Files.deleteIfExists(file.toPath())
        else replace(file, durable = true) { RiverPilotJson.encodeToStream(placed, it) }
        return placed to older
    }

    fun readCache(): Cache {
        val hosts = records<Sidebar>("sidebar", SIDEBAR_BYTES).mapNotNull(Sidebar::offline)
        val transcripts = records<Conversation>("threads", THREAD_BYTES).mapNotNull { row ->
            val items = row.replica ?: row.items ?: return@mapNotNull null
            ThreadKey(row.host, row.thread) to TranscriptState(loaded = true, before = row.before, hubCopy = row.replica != null).withItems(items)
        }.toMap()
        return Cache(hosts, transcripts)
    }

    fun saveSidebar(host: HostState) {
        val snapshot = host.snapshot?.copy(warps = host.warps, repoUrls = host.repoUrls) ?: return
        val file = File(File(directory, "sidebar"), fileId(host.id))
        if (writeSidebar(file, snapshot, host)) {
            trim(file.parentFile!!)
        }
        // If even the smallest tier (host metadata + capabilities + warps with zero rows) still
        // exceeds SIDEBAR_BYTES, keep any previous cached sidebar intact rather than deleting it.
    }

    private fun writeSidebar(file: File, snapshot: Snapshot, host: HostState): Boolean {
        fun record(data: Snapshot) = Sidebar(
            host.id, host.name, host.lastSeen,
            snapshot = data.takeUnless { host.hubCopy }, replica = data.takeIf { host.hubCopy },
            savedOrder = host.savedOrder,
        )
        if (writeBoundedRecord(file, record(snapshot), SIDEBAR_BYTES)) return true

        // Fallback tiers only run for >8 MiB snapshots: check fit with a zero-disk counting sink
        // first so failing tiers never spill 8 MiB temp files to disk.
        fun fit(snapshot: Snapshot): Boolean {
            val candidate = record(snapshot)
            return fitsWithinLimit(candidate, SIDEBAR_BYTES) &&
                writeBoundedRecord(file, candidate, SIDEBAR_BYTES)
        }

        // Keep the full sidebar when stripping non-pending items and repo URLs is enough.
        val pendingItems = snapshot.items.filter { it.isPendingRequest }
        if (fit(snapshot.copy(items = pendingItems, repoUrls = null))) return true

        // Fallback for large hosts whose full Snapshot exceeds SIDEBAR_BYTES: keep sidebarThreads
        // (synthesized from non-retired threads for older daemons), warps, capabilities,
        // retiredTitles, alerts, and pending requests if they fit, stripping heavy payloads so a
        // cached thread list is never silently deleted.
        val sidebarRows =
            snapshot.sidebarThreads
                ?: snapshot.threads
                    .filter { it.placement != Placement.Retired }
                    .map { thread ->
                        SidebarThread(
                            id = thread.id,
                            host = host.id,
                            title = thread.title,
                            placement = thread.placement,
                            position = thread.position,
                            warp = thread.warp,
                            parent = thread.parent,
                            status = thread.status,
                            unread = thread.unread,
                            compacting = thread.compacting,
                            role = thread.role,
                            delegation = thread.delegation,
                            lastUsedAt = thread.lastUsedAt,
                            sidebarPending = thread.sidebarPending,
                            indicator = thread.indicator,
                            delegate = thread.delegate,
                        )
                    }

        val lightweight =
            Snapshot(
                threads = emptyList(),
                items = pendingItems,
                queued = emptyList(),
                alerts = snapshot.alerts,
                warps = host.warps,
                capabilities = snapshot.capabilities,
                sidebarThreads = sidebarRows,
                retiredTitles = snapshot.retiredTitles,
            )
        if (fit(lightweight)) return true

        val withoutPending = lightweight.copy(items = emptyList())
        if (fit(withoutPending)) return true

        val sidebarIds = sidebarRows.mapTo(HashSet()) { it.id }
        val scopedAlerts = snapshot.alerts.filterKeys { it in sidebarIds }
        val withoutRetired = withoutPending.copy(retiredTitles = null, alerts = scopedAlerts)
        if (fit(withoutRetired)) return true

        val minimal = withoutRetired.copy(alerts = emptyMap())
        if (fit(minimal)) return true

        val cappedRows =
            sidebarRows
                .sortedWith(
                    compareBy<SidebarThread>(
                        { if (it.placement == Placement.Active) 0 else 1 },
                        { it.position ?: Int.MAX_VALUE },
                        { it.id },
                    )
                )
                .map { entry ->
                    val cappedTitle = truncateTitle(entry.title)
                    if (cappedTitle.length < entry.title.length) {
                        entry.copy(title = cappedTitle)
                    } else {
                        entry
                    }
                }
        if (fit(minimal.copy(sidebarThreads = cappedRows))) return true

        // If even capped titles overflow, prefer caching rows to keeping the extra order keys.
        fun partial(count: Int) = record(minimal.copy(sidebarThreads = cappedRows.take(count)))
            .copy(savedOrder = host.savedOrder?.let { emptyList() })
        var low = 0
        var high = cappedRows.size
        var bestMid = -1
        while (low <= high) {
            val mid = (low + high) ushr 1
            val attempt = partial(mid)
            if (fitsWithinLimit(attempt, SIDEBAR_BYTES)) {
                bestMid = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        if (bestMid >= 0) {
            return writeBoundedRecord(
                file,
                partial(bestMid),
                SIDEBAR_BYTES,
            )
        }
        return false
    }

    private fun truncateTitle(title: String): String {
        if (title.length <= MAX_FALLBACK_TITLE_CHARS) return title
        var end = MAX_FALLBACK_TITLE_CHARS
        if (end > 0 && Character.isHighSurrogate(title[end - 1])) end--
        return title.substring(0, end)
    }

    fun saveConversation(key: ThreadKey, state: TranscriptState?) {
        val folder = File(directory, "threads")
        val file = File(folder, fileId(key.host + "\u0000" + key.thread))
        if (state == null) {
            Files.deleteIfExists(file.toPath())
            return
        }
        var items = state.items.takeLast(160).map { item ->
            // Tool output is already fetched on demand. Avoid persisting whole large replies as a preview.
            val text = item.text.take(4096)
            item.copy(
                text = text,
                textBytes = if (text.length < item.text.length) item.textBytes ?: item.text.utf8ByteLength().toLong() else item.textBytes,
                tool = item.tool?.let { tool -> tool.copy(output = null, outputBytes = tool.outputBytes ?: tool.output?.utf8ByteLength()?.toLong()) },
            )
        }
        while (true) {
            if (items.isEmpty() && state.items.isNotEmpty()) {
                Files.deleteIfExists(file.toPath())
                return
            }
            val before = if (items.size < state.items.size) items.firstOrNull()?.seq ?: state.before else state.before
            val row = if (state.hubCopy) Conversation(key.host, key.thread, before, replica = items)
                else Conversation(key.host, key.thread, before, items = items)
            if (writeBoundedRecord(file, row, THREAD_BYTES)) {
                trim(folder)
                return
            }
            if (items.isEmpty()) {
                Files.deleteIfExists(file.toPath())
                return
            }
            items = items.takeLast(items.size / 2)
        }
    }

    private inline fun <reified T> records(folder: String, maxBytes: Int): List<T> =
        File(directory, folder).listFiles().orEmpty()
            .filter { it.isFile && !it.name.endsWith(".tmp") && it.length() <= maxBytes }
            .sortedByDescending(File::lastModified).take(COUNT).mapNotNull {
                // Cache entries can be fetched again independently. An unreadable outbox must be preserved.
                runCatching { it.inputStream().buffered().use { input -> RiverPilotJson.decodeFromStream<T>(input) } }.getOrNull()
            }

    private fun cacheFiles() = listOf("sidebar", "threads").flatMap { File(directory, it).listFiles().orEmpty().toList() }

    fun cacheBytes(): Long = cacheFiles().sumOf(File::length)

    fun clearCache() {
        cacheFiles().forEach { Files.deleteIfExists(it.toPath()) }
    }

    /** Removes cached sidebar and conversation previews for `hostId`; never touches the outbox. */
    fun deleteHostCache(hostId: String) {
        Files.deleteIfExists(File(File(directory, "sidebar"), fileId(hostId)).toPath())
        val threads = File(directory, "threads").listFiles().orEmpty()
        for (file in threads) {
            if (!file.isFile || file.name.endsWith(".tmp")) continue
            val host =
                runCatching {
                    file.inputStream().buffered().use { input ->
                        RiverPilotJson.decodeFromStream<HostHeader>(input).host
                    }
                }.getOrNull()
            if (host == hostId) Files.deleteIfExists(file.toPath())
        }
    }

    private class TooLarge : IOException()

    /** Checks whether JSON-encoding `value` fits in `limit` bytes without writing temp files. */
    private inline fun <reified T> fitsWithinLimit(value: T, limit: Int): Boolean {
        val counter =
            object : OutputStream() {
                private var written = 0

                override fun write(b: Int) {
                    if (written >= limit) throw TooLarge()
                    written++
                }

                override fun write(chunk: ByteArray, offset: Int, length: Int) {
                    if (length > limit - written) throw TooLarge()
                    written += length
                }
            }
        return try {
            RiverPilotJson.encodeToStream(value, counter)
            true
        } catch (_: TooLarge) {
            false
        }
    }

    /**
     * Unsynchronized bounded output stream that buffers in RAM up to [SPILL_THRESHOLD_BYTES]
     * (never exceeding [limit], and never calling `toByteArray()`) and spills directly to the
     * `.tmp` file only if a record grows larger than [SPILL_THRESHOLD_BYTES]. Failed `TooLarge`
     * attempts within the spill threshold avoid creating/deleting `.tmp` on disk, while multi-MB
     * sidebars stream directly to disk without multi-MB `ByteArrayOutputStream` doubling.
     */
    private class BoundedSpillOutputStream(
        private val temp: File,
        private val limit: Int,
    ) : OutputStream() {
        private val maxRam = minOf(limit, SPILL_THRESHOLD_BYTES)
        private var buffer = ByteArray(minOf(maxRam, INITIAL_BUFFER_BYTES))
        private var buffered = 0
        private var written = 0
        private var fileOut: FileOutputStream? = null

        override fun write(b: Int) {
            if (written >= limit) throw TooLarge()
            if (buffered == buffer.size) {
                if (fileOut == null && buffer.size < maxRam) {
                    growBuffer(1)
                } else {
                    spillOrFlush()
                }
            }
            buffer[buffered++] = b.toByte()
            written++
        }

        override fun write(chunk: ByteArray, offset: Int, length: Int) {
            if (length <= 0) return
            if (length > limit - written) throw TooLarge()
            written += length
            if (fileOut == null) {
                val needed = buffered + length
                if (needed <= maxRam) {
                    if (needed > buffer.size) growBuffer(length)
                    System.arraycopy(chunk, offset, buffer, buffered, length)
                    buffered = needed
                    return
                }
                spillOrFlush()
            }
            val space = buffer.size - buffered
            if (length <= space) {
                System.arraycopy(chunk, offset, buffer, buffered, length)
                buffered += length
                return
            }
            if (buffered > 0) flushToDisk()
            if (length >= buffer.size) {
                fileOut!!.write(chunk, offset, length)
            } else {
                System.arraycopy(chunk, offset, buffer, 0, length)
                buffered = length
            }
        }

        fun commitToDisk() {
            val out = fileOut ?: FileOutputStream(temp).also { fileOut = it }
            if (buffered > 0) {
                out.write(buffer, 0, buffered)
                buffered = 0
            }
            out.close()
            fileOut = null
        }

        fun abort() {
            val out = fileOut
            fileOut = null
            if (out != null) {
                runCatching { out.close() }
                Files.deleteIfExists(temp.toPath())
            }
        }

        private fun growBuffer(extra: Int) {
            val minCap = buffered + extra
            val nextCap = minOf(maxOf(buffer.size * 2, minCap), maxRam)
            buffer = buffer.copyOf(nextCap)
        }

        private fun spillOrFlush() {
            if (fileOut == null) {
                val parent = temp.parentFile!!
                if (!parent.isDirectory) Files.createDirectories(parent.toPath())
                fileOut = FileOutputStream(temp)
            }
            flushToDisk()
            if (buffer.size > STREAM_BUFFER_BYTES) {
                buffer = ByteArray(STREAM_BUFFER_BYTES)
            }
        }

        private fun flushToDisk() {
            if (buffered > 0) {
                fileOut!!.write(buffer, 0, buffered)
                buffered = 0
            }
        }
    }

    /**
     * Streams JSON through [BoundedSpillOutputStream] and atomically replaces `file` only when the
     * record fits within `limit` bytes.
     */
    private inline fun <reified T> writeBoundedRecord(file: File, value: T, limit: Int): Boolean {
        val parent = file.parentFile!!
        if (!parent.isDirectory) Files.createDirectories(parent.toPath())
        val temp = File(parent, file.name + ".tmp")
        val sink = BoundedSpillOutputStream(temp, limit)
        var moved = false
        try {
            RiverPilotJson.encodeToStream(value, sink)
            sink.commitToDisk()
            Files.move(temp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            moved = true
            return true
        } catch (_: TooLarge) {
            sink.abort()
            return false
        } finally {
            if (!moved) {
                sink.abort()
                Files.deleteIfExists(temp.toPath())
            }
        }
    }

    private fun trim(folder: File) {
        folder.listFiles().orEmpty().filter { !it.name.endsWith(".tmp") }
            .sortedByDescending(File::lastModified).drop(COUNT).forEach { Files.deleteIfExists(it.toPath()) }
    }

    private fun replace(file: File, durable: Boolean = false, write: (OutputStream) -> Unit) {
        Files.createDirectories(file.parentFile!!.toPath())
        val temp = File(file.parentFile, file.name + ".tmp")
        FileOutputStream(temp).use { output ->
            write(output)
            if (durable) output.fd.sync()
        }
        Files.move(temp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
    }

    companion object {
        private const val COUNT = 8
        private const val THREAD_BYTES = 512 * 1024
        private const val SIDEBAR_BYTES = 8 * 1024 * 1024
        private const val INITIAL_BUFFER_BYTES = 32 * 1024
        private const val STREAM_BUFFER_BYTES = 16 * 1024
        private const val SPILL_THRESHOLD_BYTES = 512 * 1024
        private const val MAX_FALLBACK_TITLE_CHARS = 512
        const val CACHE_BUDGET_BYTES: Long = COUNT.toLong() * (SIDEBAR_BYTES + THREAD_BYTES)
        private fun fileId(value: String) = UUID.nameUUIDFromBytes(value.toByteArray()).toString()
    }
}
